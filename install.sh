#!/usr/bin/env bash
# Keepbox installer for one Linux machine: a server, a VM, or a container (LXC on
# Proxmox VE or elsewhere). Needs systemd and one of:
#   Debian 12 or 13, Ubuntu 22.04 or newer               (apt)
#   Fedora 42+, RHEL / Rocky / AlmaLinux / CentOS Stream 9 or 10   (dnf)
# on amd64 or arm64. Anything else: use the Docker Compose setup (deploy/docker).
#
# Runs as root. Installs everything Keepbox needs on this machine: PostgreSQL 18 +
# pgvector, Valkey (or Redis), ffmpeg, Collabora Online (office documents; amd64
# only on dnf systems, and --no-office leaves it out), Caddy (the web front door)
# and Keepbox itself.
#
#   keepbox-install.sh install [--release FILE] [--url URL]  everything, ready to use
#   keepbox-install.sh prepare [--release FILE]              template stage: no secrets, no database yet
#   keepbox-install.sh configure [--url URL]                 first-boot stage (run by keepbox-firstboot.service)
#   keepbox-install.sh update [--release FILE]               build the new version, migrate, switch, restart
#   keepbox-install.sh check-update                          is there a newer release?
#   keepbox-install.sh auto-update on|off                    install new releases by themselves (daily check)
#   keepbox-install.sh set-url URL [--behind-proxy]          change the address (https://… gets a certificate)
#   keepbox-install.sh cleanup-template                      strip machine identity before packing a template
#   keepbox-install.sh status
#
# Straight from the website:  curl -fsSL https://keepbox.cloud/install.sh | sudo bash -s -- install
#
# --behind-proxy (install, configure, set-url): another reverse proxy in front
# (e.g. the one already serving ownCloud) terminates TLS for an https:// URL and
# forwards plain HTTP to this machine's port 80. Caddy then gets no certificate.
# --no-office (install, prepare): no office server; documents don't open for
# editing in the browser.
#
# FILE is a release tarball made by deploy/release.sh (or an http(s) URL to one).
# Without --release: the latest release from keepbox.cloud, whose signature is
# checked against the key below before anything is unpacked.
#
# Updates: Admin → Updates in the web app asks keepbox-updater.service (root) to
# run `update`; a daily timer checks for new releases and, with auto-update on,
# installs them. The check is one plain HTTPS request to keepbox.cloud that
# carries nothing about this server. Turn it off with
#   systemctl disable --now keepbox-update-check.timer
set -Eeuo pipefail
# pct exec passes the host's locale, which the container may not have.
export LC_ALL=C.UTF-8 LANG=C.UTF-8

APP_DIR=/opt/keepbox
RELEASES=$APP_DIR/releases
CURRENT=$APP_DIR/current
DATA=/var/lib/keepbox
STORAGE=$DATA/storage
MODELS=$DATA/models
CACHE=$DATA/cache
ETC=/etc/keepbox
ENV_FILE=$ETC/keepbox.env
SELF=/usr/local/sbin/keepbox-install.sh
# This script's own file; empty when it's piped in (curl … | bash).
SCRIPT=${BASH_SOURCE[0]:-}
NODE_MAJOR=24
PG_MAJOR=18
KEEP_RELEASES=3
SITE=${KEEPBOX_SITE:-https://keepbox.cloud}
# Releases are signed with this key (ssh-keygen -Y sign, namespace keepbox-release).
RELEASE_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINxj6+cyeZm/4zpKCpVnaw8J9PVpgj3O5TvSIFyiQTvs"
# The updater: root keeps its state where the keepbox account can't write;
# the web app asks for things by creating files in the inbox.
UPDATER_STATE=/var/lib/keepbox-updater
UPDATE_INBOX=$DATA/update-requests
BEHIND=""
NO_OFFICE=""

log() { printf '\033[1;32m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31merror:\033[0m %s\n' "$*" >&2
  exit 1
}
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

[[ $EUID -eq 0 ]] || die "run as root"
[[ -d /run/systemd/system ]] || die "this machine doesn't run systemd; use the Docker Compose setup (deploy/docker) instead"

# ---------------------------------------------------------------------------
# Which Linux: package manager, and the names services have on it
# ---------------------------------------------------------------------------
. /etc/os-release
FAMILY=""                 # apt | dnf
CODENAME=${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}
ARCH=$(uname -m)          # x86_64 | aarch64
PG_BIN=/usr/lib/postgresql/$PG_MAJOR/bin
PG_SERVICE=postgresql
KV_SERVICE=valkey-server
case " ${ID:-} ${ID_LIKE:-} " in
  *" debian "* | *" ubuntu "*) FAMILY=apt ;;
  *" fedora "* | *" rhel "* | *" centos "*) FAMILY=dnf ;;
esac
[[ $ARCH == x86_64 || $ARCH == aarch64 ]] || die "Keepbox runs on amd64 or arm64; this is $ARCH"
[[ -n $FAMILY ]] || die "${PRETTY_NAME:-this Linux} isn't supported by this installer (Debian, Ubuntu, Fedora and RHEL-like are). Use the Docker Compose setup (deploy/docker) instead."

# What a previous run installed decides the names (an update finds the same ones).
detect_services() {
  if [[ $FAMILY == dnf ]]; then
    if [[ -x /usr/pgsql-$PG_MAJOR/bin/postgres ]]; then
      PG_BIN=/usr/pgsql-$PG_MAJOR/bin PG_SERVICE=postgresql-$PG_MAJOR
    else
      PG_BIN=/usr/bin PG_SERVICE=postgresql
    fi
    KV_SERVICE=valkey
    if ! unit_exists valkey && unit_exists redis; then KV_SERVICE=redis; fi
  else
    KV_SERVICE=valkey-server
    if ! unit_exists valkey-server && unit_exists redis-server; then KV_SERVICE=redis-server; fi
  fi
}
unit_exists() { [[ -f /lib/systemd/system/$1.service || -f /usr/lib/systemd/system/$1.service ]]; }
detect_services

has_office() { command -v coolwsd >/dev/null; }

as_keepbox() { runuser -u keepbox -- env HOME=$DATA COREPACK_ENABLE_DOWNLOAD_PROMPT=0 NEXT_TELEMETRY_DISABLED=1 "$@"; }

# ---------------------------------------------------------------------------
# System packages
# ---------------------------------------------------------------------------
install_packages() {
  log "Installing system packages (${PRETTY_NAME:-$ID}, $ARCH)"
  "install_packages_$FAMILY"
  detect_services
  corepack enable

  id keepbox >/dev/null 2>&1 || useradd --system --home-dir $DATA --shell /usr/sbin/nologin keepbox
  install -d -o keepbox -g keepbox -m 0750 $DATA $STORAGE $MODELS $CACHE
  install -d -o root -g root -m 0755 $APP_DIR $RELEASES
  install -d -o root -g keepbox -m 0750 $ETC
  install_self
}

# Keep a copy of this script as $SELF (run from the website through a pipe,
# there's no file: fetch it, checked against the signed release list).
install_self() {
  if [[ -n $SCRIPT && -f $SCRIPT ]]; then
    [[ $SCRIPT -ef $SELF ]] || install -m 0755 "$SCRIPT" $SELF
  else
    fetch_installer "$(fetch_manifest)" $SELF
  fi
}

# Whether apt can install a package (it has a candidate version).
apt_has() {
  local candidate
  candidate=$(apt-cache policy "$1" 2>/dev/null | sed -n 's/^ *Candidate: //p')
  [[ -n $candidate && $candidate != '(none)' ]]
}

install_packages_apt() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q --no-install-recommends \
    ca-certificates curl gnupg openssl openssh-client locales tzdata perl iproute2
  apt_has ffmpeg || die "no ffmpeg package: enable Ubuntu's universe repository (add-apt-repository universe) and try again"
  # Valkey where the distribution has it (Debian 13, Ubuntu 25.04+); Redis otherwise, which speaks the same protocol.
  local kv=valkey-server
  apt_has valkey-server || kv=redis-server
  apt-get install -y -q --no-install-recommends ffmpeg "$kv"

  # Caddy: the distribution's (Debian 12+, Ubuntu 24.04+), or Caddy's own repository.
  if ! apt_has caddy; then
    log "Adding Caddy's repository"
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key |
      gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    echo "deb [signed-by=/usr/share/keyrings/caddy-stable-archive-keyring.gpg] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main" \
      >/etc/apt/sources.list.d/caddy-stable.list
    apt-get update -q
  fi
  apt-get install -y -q caddy

  # Node.js 24 (NodeSource).
  if ! node --version 2>/dev/null | grep -q "^v$NODE_MAJOR\."; then
    log "Installing Node.js $NODE_MAJOR"
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key |
      gpg --dearmor --yes -o /usr/share/keyrings/nodesource.gpg
    echo "deb [signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_$NODE_MAJOR.x nodistro main" \
      >/etc/apt/sources.list.d/nodesource.list
    apt-get update -q
    apt-get install -y -q nodejs
  fi

  # PostgreSQL 18 + pgvector (PostgreSQL's own apt repository).
  if [[ ! -x /usr/lib/postgresql/$PG_MAJOR/bin/postgres ]]; then
    log "Installing PostgreSQL $PG_MAJOR"
    [[ -n $CODENAME ]] || die "can't tell which ${PRETTY_NAME:-release} this is (no VERSION_CODENAME)"
    install -d /usr/share/postgresql-common/pgdg
    curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
      https://www.postgresql.org/media/keys/ACCC4CF8.asc
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt $CODENAME-pgdg main" \
      >/etc/apt/sources.list.d/pgdg.list
    apt-get update -q
    apt-get install -y -q "postgresql-$PG_MAJOR" "postgresql-$PG_MAJOR-pgvector"
  fi

  # Collabora Online (CODE) for office documents: one repository for every Debian and Ubuntu.
  if [[ -z $NO_OFFICE ]] && ! has_office; then
    log "Installing Collabora Online"
    curl -fsSL -o /usr/share/keyrings/collaboraonline-release-keyring.gpg \
      https://collaboraoffice.com/downloads/gpg/collaboraonline-release-keyring.gpg
    cat >/etc/apt/sources.list.d/collaboraonline.sources <<'EOF'
Types: deb
URIs: https://www.collaboraoffice.com/repos/CollaboraOnline/CODE-deb
Suites: ./
Signed-By: /usr/share/keyrings/collaboraonline-release-keyring.gpg
EOF
    apt-get update -q
    apt-get install -y -q coolwsd code-brand
  fi
}

install_packages_dnf() {
  local dist n
  if [[ ${ID:-} == fedora ]]; then dist=fedora n=$(rpm -E %fedora); else dist=el n=$(rpm -E %rhel); fi
  # Minimal images have curl-minimal, which does what's needed here; replacing it conflicts.
  dnf install -y -q dnf-plugins-core ca-certificates openssl openssh perl tar gzip findutils procps-ng iproute util-linux \
    $(command -v curl >/dev/null || echo curl)
  if [[ $dist == el ]]; then
    # EPEL (Valkey, and what RPM Fusion's ffmpeg needs), with CodeReady Builder beside it.
    rpm -q epel-release >/dev/null ||
      dnf install -y -q epel-release ||
      dnf install -y -q "https://dl.fedoraproject.org/pub/epel/epel-release-latest-$n.noarch.rpm"
    crb enable >/dev/null 2>&1 || dnf config-manager --set-enabled crb 2>/dev/null ||
      warn "couldn't turn on CodeReady Builder; on RHEL: subscription-manager repos --enable codeready-builder-for-rhel-$n-$ARCH-rpms"
    # EL 9 offers older Node.js and PostgreSQL as modules; they'd hide the versions installed below.
    dnf module disable -y -q nodejs postgresql >/dev/null 2>&1 || true
  fi

  # ffmpeg with H.264 (the distributions' own builds leave it out): RPM Fusion's.
  rpm -q rpmfusion-free-release >/dev/null ||
    dnf install -y -q "https://mirrors.rpmfusion.org/free/$dist/rpmfusion-free-release-$n.noarch.rpm"
  dnf install -y -q --allowerasing ffmpeg
  dnf install -y -q valkey || dnf install -y -q redis

  if ! dnf install -y -q caddy; then
    log "Adding Caddy's repository"
    dnf copr enable -y -q @caddy/caddy
    dnf install -y -q caddy
  fi

  # Node.js 24 (NodeSource), ahead of the distribution's own.
  if ! node --version 2>/dev/null | grep -q "^v$NODE_MAJOR\."; then
    log "Installing Node.js $NODE_MAJOR"
    cat >/etc/yum.repos.d/nodesource-nodejs.repo <<EOF
[nodesource-nodejs]
name=Node.js $NODE_MAJOR (NodeSource)
baseurl=https://rpm.nodesource.com/pub_$NODE_MAJOR.x/nodistro/nodejs/\$basearch
priority=9
enabled=1
gpgcheck=1
gpgkey=https://rpm.nodesource.com/gpgkey/ns-operations-public.key
EOF
    dnf install -y -q --allowerasing nodejs
  fi

  # PostgreSQL 18 + pgvector: PostgreSQL's own repository where it has this release and
  # CPU, otherwise the distribution's (Fedora's is 18 from Fedora 43).
  local pgdg
  if [[ $dist == fedora ]]; then
    pgdg="https://download.postgresql.org/pub/repos/yum/reporpms/F-$n-$ARCH/pgdg-fedora-repo-latest.noarch.rpm"
  else
    pgdg="https://download.postgresql.org/pub/repos/yum/reporpms/EL-$n-$ARCH/pgdg-redhat-repo-latest.noarch.rpm"
  fi
  # Peer for the postgres account, passwords over TCP (some defaults say ident).
  export PGSETUP_INITDB_OPTIONS="--auth-local=peer --auth-host=scram-sha-256 --encoding=UTF8 --locale=C.UTF-8"
  if [[ -x /usr/pgsql-$PG_MAJOR/bin/postgres ]] || { ! rpm -q postgresql-server >/dev/null && curl -fsSI -o /dev/null "$pgdg"; }; then
    if [[ ! -x /usr/pgsql-$PG_MAJOR/bin/postgres ]]; then
      log "Installing PostgreSQL $PG_MAJOR"
      rpm -q pgdg-redhat-repo pgdg-fedora-repo >/dev/null 2>&1 || dnf install -y -q "$pgdg" || true
      dnf install -y -q "postgresql$PG_MAJOR-server" "postgresql$PG_MAJOR-contrib" "pgvector_$PG_MAJOR"
    fi
    [[ -f /var/lib/pgsql/$PG_MAJOR/data/PG_VERSION ]] || "/usr/pgsql-$PG_MAJOR/bin/postgresql-$PG_MAJOR-setup" initdb
  else
    log "Installing PostgreSQL"
    dnf install -y -q postgresql-server postgresql-contrib pgvector
    local major
    major=$(postgres --version | grep -oE '[0-9]+' | head -1)
    [[ $major -ge $PG_MAJOR ]] || die "Keepbox needs PostgreSQL $PG_MAJOR or newer; ${PRETTY_NAME:-this release} has $major"
    [[ -f /var/lib/pgsql/data/PG_VERSION ]] || postgresql-setup --initdb
  fi

  # Collabora Online (CODE): its rpm packages are built for amd64 only.
  if [[ -z $NO_OFFICE ]] && ! has_office; then
    if [[ $ARCH != x86_64 ]]; then
      warn "Collabora Online has no $ARCH packages for ${PRETTY_NAME:-this release}: documents won't open for editing in the browser"
    else
      log "Installing Collabora Online"
      rpm --import https://www.collaboraoffice.com/repos/CollaboraOnline/CODE-rpm/repodata/repomd.xml.key
      cat >/etc/yum.repos.d/collaboraonline.repo <<'EOF'
[collaboraonline]
name=Collabora Online (CODE)
baseurl=https://www.collaboraoffice.com/repos/CollaboraOnline/CODE-rpm
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://www.collaboraoffice.com/repos/CollaboraOnline/CODE-rpm/repodata/repomd.xml.key
EOF
      dnf install -y -q coolwsd CODE-brand
    fi
  fi

  # SELinux: Caddy forwards to Keepbox and the office server on local ports.
  if command -v getenforce >/dev/null && [[ $(getenforce) != Disabled ]]; then
    setsebool -P httpd_can_network_connect 1 || warn "couldn't set httpd_can_network_connect; Caddy may be refused by SELinux"
  fi
}

# Ports 80 and 443, when a firewall is on.
open_firewall() {
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    log "Opening ports 80 and 443 (firewalld)"
    firewall-cmd -q --permanent --add-service=http --add-service=https && firewall-cmd -q --reload
  elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    log "Opening ports 80 and 443 (ufw)"
    ufw allow 80/tcp >/dev/null && ufw allow 443/tcp >/dev/null
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Keepbox itself: unpack a release, install dependencies, build the web app
# ---------------------------------------------------------------------------
# The release list on the website: key=value lines, signed. Prints a local copy
# whose signature checked out.
fetch_manifest() {
  local dir allowed
  dir=$(mktemp -d /tmp/keepbox-manifest.XXXXXX)
  curl -fsSL -o "$dir/latest" "$SITE/releases/latest" || die "couldn't reach $SITE/releases/latest"
  curl -fsSL -o "$dir/latest.sig" "$SITE/releases/latest.sig" || die "couldn't fetch the release signature"
  command -v ssh-keygen >/dev/null || die "ssh-keygen is needed to check release signatures (package openssh-client or openssh)"
  allowed=$dir/allowed_signers
  echo "release@keepbox.cloud namespaces=\"keepbox-release\" $RELEASE_KEY" >"$allowed"
  ssh-keygen -Y verify -f "$allowed" -I release@keepbox.cloud -n keepbox-release \
    -s "$dir/latest.sig" <"$dir/latest" >/dev/null 2>&1 ||
    die "the release list at $SITE has a bad signature; not installing anything"
  echo "$dir/latest"
}

manifest_get() { # $1: manifest file, $2: key
  sed -n "s/^$2=//p" "$1" | head -1
}

fetch_latest_release() { # → prints a local tarball path
  local manifest name url sum tmp
  manifest=$(fetch_manifest)
  name=$(manifest_get "$manifest" name)
  url=$(manifest_get "$manifest" url)
  sum=$(manifest_get "$manifest" sha256)
  [[ $name =~ ^[A-Za-z0-9._-]+$ && $url == https://* && $sum =~ ^[0-9a-f]{64}$ ]] ||
    die "the release list at $SITE is incomplete"
  log "Downloading Keepbox $name"
  tmp=$(mktemp /tmp/keepbox-release.XXXXXX.tar.gz)
  curl -fL --progress-bar -o "$tmp" "$url"
  [[ $(sha256sum "$tmp" | cut -d' ' -f1) == "$sum" ]] || die "the download of $name doesn't match its signed checksum"
  echo "$tmp"
}

fetch_installer() { # $1: manifest, $2: where to put it
  local sum tmp
  sum=$(manifest_get "$1" installer_sha256)
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "the release list at $SITE names no installer"
  tmp=$(mktemp /tmp/keepbox-install.XXXXXX)
  curl -fsSL -o "$tmp" "$SITE/install.sh"
  [[ $(sha256sum "$tmp" | cut -d' ' -f1) == "$sum" ]] || die "install.sh on $SITE doesn't match its signed checksum"
  install -m 0755 "$tmp" "$2"
  rm -f "$tmp"
}

fetch_release() { # $1: file, URL or "latest" → prints a local file path
  local src=$1
  if [[ -z $src || $src == latest ]]; then
    fetch_latest_release
  elif [[ $src == http://* || $src == https://* ]]; then
    local tmp
    tmp=$(mktemp /tmp/keepbox-release.XXXXXX.tar.gz)
    curl -fL --progress-bar -o "$tmp" "$src"
    echo "$tmp"
  else
    [[ -f $src ]] || die "release file not found: $src"
    echo "$src"
  fi
}

build_release() { # $1: tarball → prints the release directory
  local tarball name dir
  tarball=$(fetch_release "$1")
  name=$(tar -xzOf "$tarball" keepbox/RELEASE | head -1)
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "not a Keepbox release (no RELEASE file): $1"
  dir=$RELEASES/$name
  if [[ -f $dir/.built ]]; then
    log "Release $name is already built"
    echo "$dir"
    return
  fi
  log "Unpacking release $name"
  rm -rf "$dir"
  install -d -o keepbox -g keepbox "$dir"
  tar -xzf "$tarball" -C "$dir" --strip-components=1 --no-same-owner
  chown -R keepbox:keepbox "$dir"

  log "Installing dependencies (a few minutes)"
  (cd "$dir" && as_keepbox corepack pnpm install --frozen-lockfile --reporter=append-only) >&2

  log "Building the web app"
  # The web app's routes to the API are fixed at build time.
  (cd "$dir/apps/web" && as_keepbox env API_INTERNAL_URL=http://127.0.0.1:4000 NODE_ENV=production \
    corepack pnpm run build) >&2

  log "Fetching face recognition models"
  (cd "$dir" && as_keepbox env KEEPBOX_MODELS_DIR=$MODELS node scripts/fetch-models.mjs) >&2

  touch "$dir/.built"
  echo "$dir"
}

prune_releases() {
  local keep
  keep=$(readlink -f $CURRENT || true)
  # Newest first; keep the current one and the few before it.
  ls -1dt $RELEASES/*/ 2>/dev/null | tail -n +$((KEEP_RELEASES + 1)) | while read -r old; do
    [[ $(readlink -f "$old") == "$keep" ]] || rm -rf "$old"
  done
}

# ---------------------------------------------------------------------------
# Services: systemd units, Caddy, Collabora
# ---------------------------------------------------------------------------
write_units() {
  log "Installing services"
  local common="User=keepbox
Group=keepbox
EnvironmentFile=$ENV_FILE
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
LimitNOFILE=65536"
  cat >/etc/systemd/system/keepbox-api.service <<EOF
[Unit]
Description=Keepbox API
After=network-online.target $PG_SERVICE.service $KV_SERVICE.service
Wants=network-online.target $PG_SERVICE.service $KV_SERVICE.service
PartOf=keepbox.target

[Service]
WorkingDirectory=$CURRENT/apps/api
ExecStart=/usr/bin/node src/main.ts
$common

[Install]
WantedBy=keepbox.target
EOF
  cat >/etc/systemd/system/keepbox-worker.service <<EOF
[Unit]
Description=Keepbox worker (thumbnails, faces, readable folders, email, webhooks)
After=network-online.target $PG_SERVICE.service $KV_SERVICE.service
Wants=network-online.target $PG_SERVICE.service $KV_SERVICE.service
PartOf=keepbox.target

[Service]
WorkingDirectory=$CURRENT/apps/worker
ExecStart=/usr/bin/node src/main.ts
Nice=5
# Several images render at once (sharp runs on libuv's thread pool, 4 by default).
Environment=UV_THREADPOOL_SIZE=16
# A runaway render restarts the worker instead of starving the whole container:
# two thirds of its memory (jobs in flight are retried).
MemoryMax=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) * 2 / 3 ))K
MemorySwapMax=0
$common

[Install]
WantedBy=keepbox.target
EOF
  cat >/etc/systemd/system/keepbox-web.service <<EOF
[Unit]
Description=Keepbox web app
After=network-online.target keepbox-api.service
PartOf=keepbox.target

[Service]
WorkingDirectory=$CURRENT/apps/web
ExecStart=$CURRENT/apps/web/node_modules/.bin/next start --hostname 127.0.0.1 --port 3000
$common

[Install]
WantedBy=keepbox.target
EOF
  cat >/etc/systemd/system/keepbox.target <<'EOF'
[Unit]
Description=Keepbox
Wants=keepbox-api.service keepbox-worker.service keepbox-web.service

[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/keepbox-firstboot.service <<EOF
[Unit]
Description=Keepbox first-boot setup (secrets, database, address)
ConditionPathExists=!$ENV_FILE
After=network-online.target $PG_SERVICE.service
Wants=network-online.target $PG_SERVICE.service
Before=keepbox.target keepbox-api.service keepbox-worker.service keepbox-web.service

[Service]
Type=oneshot
ExecStart=$SELF configure --firstboot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  write_updater_units
  systemctl daemon-reload
}

write_updater_units() {
  install -d -o root -g root -m 0755 $UPDATER_STATE
  install -d -o keepbox -g keepbox -m 0750 $UPDATE_INBOX
  cat >/etc/systemd/system/keepbox-updater.service <<EOF
[Unit]
Description=Keepbox updater (asked for from Admin → Updates)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF updater
TimeoutStartSec=2h
EOF
  cat >/etc/systemd/system/keepbox-updater.path <<EOF
[Unit]
Description=Keepbox updater requests

[Path]
PathExists=$UPDATE_INBOX/now
PathExists=$UPDATE_INBOX/check
Unit=keepbox-updater.service

[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/keepbox-update-check.service <<EOF
[Unit]
Description=Keepbox daily update check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF updater --scheduled
TimeoutStartSec=2h
EOF
  cat >/etc/systemd/system/keepbox-update-check.timer <<'EOF'
[Unit]
Description=Keepbox daily update check

[Timer]
OnCalendar=daily
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

enable_updater() {
  systemctl enable -q --now keepbox-updater.path keepbox-update-check.timer
}

# Everything on one address: the API's paths, the office server's paths, and the web app.
write_caddyfile() { # $1: public URL
  local url=$1 site trust=""
  if [[ -n $BEHIND ]]; then
    # TLS ends at the proxy in front; pass on what it says about the client and the scheme.
    # Per reverse_proxy, not the global servers option: Debian 13's Caddy is 2.6.2,
    # which doesn't have `servers { trusted_proxies static … }`.
    site=":80"
    trust=$'\n\t\t\ttrusted_proxies private_ranges'
  elif [[ $url == https://* ]]; then
    site=${url#https://}
    site=${site%%/*}
  else
    site=":80"
  fi
  cat >/etc/caddy/Caddyfile.new <<EOF
# Managed by keepbox-install.sh (set-url changes the address).
$site {
	# Text only: photos, videos and thumbnails are already compressed.
	encode {
		zstd
		gzip
		match {
			header Content-Type text/*
			header Content-Type application/json*
			header Content-Type application/javascript*
			header Content-Type application/xml*
			header Content-Type image/svg+xml*
		}
	}

	# Security headers. "?" sets one only when the app didn't (the web app and
	# the API send their own).
	# One directive each: "?" fields in one block apply only if all are missing.
	header ?X-Content-Type-Options nosniff
	header ?Referrer-Policy strict-origin-when-cross-origin
	header ?X-Frame-Options SAMEORIGIN
	header -X-Powered-By
	# HSTS only when this Caddy terminates HTTPS itself; a proxy in front sets its own.
	@https protocol https
	header @https Strict-Transport-Security "max-age=31536000"

	# The office server's admin console and its websocket stay off the public address.
	@officeAdmin path_regexp ^/((cool|lool)/(adminws|getMetrics)|(browser|loleaflet)/[^/]+/admin(/|\$))
	handle @officeAdmin {
		respond 404
	}

	@api path /api/* /.well-known/* /mcp /mcp/*
	handle @api {
		# Uploads are streamed and can be any size; live updates use server-sent events.
		reverse_proxy 127.0.0.1:4000 {
			flush_interval -1$trust
		}
	}

	@office path /browser/* /hosting/* /cool/* /lool/*
	handle @office {
		reverse_proxy 127.0.0.1:9980 {$trust
		}
	}

	handle {
		reverse_proxy 127.0.0.1:3000 {$trust
		}
	}
}
EOF
  # Only replace a working Caddyfile with one this Caddy accepts.
  if ! caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile.new >/dev/null 2>&1; then
    warn "Caddy rejected the new Caddyfile; keeping the current one ($(caddy version | head -1))"
    caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile.new 2>&1 | tail -3 >&2 || true
    rm -f /etc/caddy/Caddyfile.new
    [[ -f /etc/caddy/Caddyfile ]] || die "no usable Caddyfile"
  else
    mv /etc/caddy/Caddyfile.new /etc/caddy/Caddyfile
  fi
  systemctl enable -q caddy
  # A restart, not a reload: Debian 13's Caddy (2.6.2) can crash on a live reload.
  # Restarting takes about a second.
  systemctl restart caddy
}

configure_office() { # $1: public URL
  local url=$1 host
  host=${url#*://}
  host=${host%%/*}
  log "Configuring Collabora Online"
  # Caddy terminates TLS; Collabora speaks plain HTTP on 127.0.0.1:9980.
  coolconfig set ssl.enable false
  coolconfig set ssl.termination "$([[ $url == https://* ]] && echo true || echo false)"
  coolconfig set net.frame_ancestors "$host"
  coolconfig set welcome.enable false
  coolconfig set home_mode.enable true
  # Only Keepbox's API (on this machine) may open documents.
  perl -0pi -e 's{<alias_groups\b.*?</alias_groups>}{<alias_groups desc="Keepbox" mode="groups"><group><host desc="Keepbox API" allow="true">http://127.0.0.1:4000</host></group></alias_groups>}s' \
    /etc/coolwsd/coolwsd.xml
  systemctl enable -q coolwsd
  systemctl restart coolwsd
}

# ---------------------------------------------------------------------------
# First-time configuration: secrets, database, address
# ---------------------------------------------------------------------------
default_url() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  [[ -n $ip ]] || ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  echo "http://${ip:-localhost}"
}

configure() {
  local url=${1:-} firstboot=${2:-}
  [[ -n $url ]] || url=$(default_url)
  url=${url%/}
  systemctl enable -q --now $PG_SERVICE $KV_SERVICE
  if [[ -f $ENV_FILE ]]; then
    # Re-running after a failed first try: keep the secrets, finish the rest.
    log "Keeping the settings and secrets in $ENV_FILE"
    url=$(sed -n 's/^PUBLIC_URL=//p' $ENV_FILE)
    [[ -n $BEHIND ]] || BEHIND=$(sed -n 's/^KEEPBOX_BEHIND_PROXY=//p' $ENV_FILE)
  else
    log "Setting up the database"
    local db_password app_secret
    db_password=$(openssl rand -hex 24)
    app_secret=$(openssl rand -hex 32)
    # The application role must not be a superuser: superusers bypass row-level security (ADR-0013).
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q <<EOF
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'keepbox') THEN
    CREATE ROLE keepbox LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
  END IF;
END \$\$;
ALTER ROLE keepbox PASSWORD '$db_password';
SELECT 'CREATE DATABASE keepbox OWNER keepbox'
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'keepbox')\gexec
EOF
    # pgvector isn't a trusted extension, so it's created here, once, as the superuser.
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -d keepbox \
      -c 'CREATE EXTENSION IF NOT EXISTS vector' -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm'

    log "Writing $ENV_FILE"
    umask 027
    cat >$ENV_FILE <<EOF
# Keepbox settings. Restart after changes: systemctl restart keepbox.target
NODE_ENV=production
LOG_LEVEL=info
PUBLIC_URL=$url
INSTANCE_NAME=Keepbox
API_HOST=127.0.0.1
API_PORT=4000
API_INTERNAL_URL=http://127.0.0.1:4000
WORKER_HEALTH_PORT=4001
DATABASE_URL=postgres://keepbox:$db_password@127.0.0.1:5432/keepbox
VALKEY_URL=redis://127.0.0.1:6379
QUEUE_PREFIX=keepbox
APP_SECRET=$app_secret
STORAGE_DRIVER=local
STORAGE_LOCAL_ROOT=$STORAGE
KEEPBOX_MODELS_DIR=$MODELS
CACHE_DIR=$CACHE
KEEPBOX_BEHIND_PROXY=$BEHIND
KEEPBOX_UPDATER_STATE=$UPDATER_STATE
KEEPBOX_UPDATE_INBOX=$UPDATE_INBOX
EOF
    if has_office; then
      cat >>$ENV_FILE <<EOF
OFFICE_URL=$url
OFFICE_DISCOVERY_URL=http://127.0.0.1:9980
OFFICE_WOPI_URL=http://127.0.0.1:4000
EOF
    fi
    chown root:keepbox $ENV_FILE
    chmod 0640 $ENV_FILE
    umask 022
  fi

  migrate
  write_caddyfile "$url"
  if has_office; then configure_office "$url"; fi
  open_firewall
  systemctl enable -q keepbox.target keepbox-api keepbox-worker keepbox-web
  if [[ -n $firstboot ]]; then
    # Running inside keepbox-firstboot.service, which Keepbox's services wait for: don't wait back.
    systemctl start --no-block keepbox.target
    log "Keepbox is starting at $url"
    return
  fi
  systemctl start keepbox.target
  wait_healthy
  log "Keepbox is running at $url"
  log "Open $url/setup to create the first administrator."
}

migrate() {
  log "Updating the database"
  (cd $CURRENT && runuser -u keepbox -- node --env-file=$ENV_FILE packages/db/src/migrate.ts)
}

wait_healthy() {
  local i
  for i in $(seq 1 90); do
    if curl -fsS -o /dev/null http://127.0.0.1:4000/readyz && curl -fsS -o /dev/null http://127.0.0.1:3000/; then
      return 0
    fi
    sleep 2
  done
  warn "Keepbox didn't answer within 3 minutes. Check: journalctl -u keepbox-api -u keepbox-web -u keepbox-worker"
  return 1
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_prepare() { # template stage: software only
  local release=$1
  install_packages
  local dir
  dir=$(build_release "$release")
  ln -sfn "$dir" $CURRENT
  write_units
  systemctl enable -q keepbox-firstboot.service keepbox-updater.path keepbox-update-check.timer
  # Nothing runs until first boot has made its secrets and database.
  systemctl disable -q --now caddy 2>/dev/null || true
  if has_office; then systemctl disable -q --now coolwsd 2>/dev/null || true; fi
}

cmd_install() {
  local release=$1 url=$2
  cmd_prepare "$release"
  configure "$url"
  enable_updater
}

# Settings added since an installation was configured get their defaults.
upgrade_env() {
  install -d -o keepbox -g keepbox -m 0750 $CACHE
  grep -q '^CACHE_DIR=' $ENV_FILE || echo "CACHE_DIR=$CACHE" >>$ENV_FILE
  grep -q '^KEEPBOX_UPDATER_STATE=' $ENV_FILE || echo "KEEPBOX_UPDATER_STATE=$UPDATER_STATE" >>$ENV_FILE
  grep -q '^KEEPBOX_UPDATE_INBOX=' $ENV_FILE || echo "KEEPBOX_UPDATE_INBOX=$UPDATE_INBOX" >>$ENV_FILE
}

# The Caddyfile follows the installer's template (same address and proxy mode).
refresh_caddyfile() {
  BEHIND=$(sed -n 's/^KEEPBOX_BEHIND_PROXY=//p' $ENV_FILE)
  write_caddyfile "$(sed -n 's/^PUBLIC_URL=//p' $ENV_FILE)"
}

# ---------------------------------------------------------------------------
# Installations from before the rename (the product was called Nuvola until
# 2026-12): carry them over once, on the first update. Data never moves to
# another disk; each old path keeps working through a symlink.
# ---------------------------------------------------------------------------
adopt_former_install() {
  local old_etc=/etc/nuvola old_app=/opt/nuvola old_data=/var/lib/nuvola
  [[ -f $old_etc/nuvola.env && ! -e $ENV_FILE ]] || return 0
  log "Carrying over the installation from before the rename (Nuvola → Keepbox)"

  systemctl stop nuvola.target nuvola-web nuvola-worker nuvola-api 2>/dev/null || true
  systemctl disable -q nuvola.target nuvola-api nuvola-worker nuvola-web nuvola-firstboot 2>/dev/null || true
  rm -f /etc/systemd/system/nuvola-{api,worker,web,firstboot}.service /etc/systemd/system/nuvola.target
  systemctl daemon-reload

  # The system account keeps its uid and gid, so every file stays its own.
  if id nuvola >/dev/null 2>&1 && ! id keepbox >/dev/null 2>&1; then
    usermod -l keepbox nuvola
    groupmod -n keepbox nuvola
    usermod -d $DATA keepbox
  fi

  # The database and its role: renamed in place, password unchanged.
  local db_password
  db_password=$(sed -n 's#^DATABASE_URL=postgres://[^:]*:\([^@]*\)@.*#\1#p' $old_etc/nuvola.env)
  runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'nuvola' AND pid <> pg_backend_pid();
DO \$\$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_database WHERE datname = 'nuvola')
     AND NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'keepbox') THEN
    EXECUTE 'ALTER DATABASE nuvola RENAME TO keepbox';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'nuvola')
     AND NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'keepbox') THEN
    EXECUTE 'ALTER ROLE nuvola RENAME TO keepbox';
  END IF;
END \$\$;
SQL
  # Renaming a role clears an MD5 password; set it again either way.
  if [[ -n $db_password ]]; then
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -c "ALTER ROLE keepbox PASSWORD '$db_password'"
  fi

  # Program files: moved, and the current release re-pointed.
  if [[ -d $old_app && ! -e $APP_DIR ]]; then
    mv $old_app $APP_DIR
    ln -s $APP_DIR $old_app
    local release
    release=$(basename "$(readlink $CURRENT)")
    if [[ -d $RELEASES/$release ]]; then ln -sfn "$RELEASES/$release" $CURRENT; fi
  fi

  # Data: moved unless a disk is mounted inside it (a Proxmox mount point can't
  # follow a symlink), in which case it stays and the new path points to it.
  if [[ -d $old_data && ! -e $DATA ]]; then
    if findmnt -rno TARGET | grep -q "^$old_data/"; then
      ln -s $old_data $DATA
      warn "A disk is mounted inside $old_data, so the data stays there and $DATA points to it."
      warn "To finish later: stop the container, move its mount point to $DATA/storage, start it, then run"
      warn "  rm $DATA && mv $old_data $DATA && ln -s $DATA $old_data"
    else
      mv $old_data $DATA
      ln -s $DATA $old_data
    fi
  fi

  # Settings: new names for the renamed variables, paths and database.
  install -d -o root -g keepbox -m 0750 $ETC
  sed -E \
    -e 's#^NUVOLA_#KEEPBOX_#' \
    -e "s#$old_data#$DATA#g; s#$old_app#$APP_DIR#g" \
    -e 's#^INSTANCE_NAME=Nuvola$#INSTANCE_NAME=Keepbox#' \
    -e 's#^(DATABASE_URL=postgres://)nuvola:#\1keepbox:#; s#^(DATABASE_URL=.*)/nuvola$#\1/keepbox#' \
    -e 's#^\# Nuvola settings\. Restart after changes: systemctl restart nuvola\.target$#\# Keepbox settings. Restart after changes: systemctl restart keepbox.target#' \
    $old_etc/nuvola.env >$ENV_FILE
  # QUEUE_PREFIX stays as it was, so jobs waiting in the queue still run.
  chown root:keepbox $ENV_FILE
  chmod 0640 $ENV_FILE
  mv $old_etc/nuvola.env $old_etc/nuvola.env.before-keepbox
  rm -f /usr/local/sbin/nuvola-install.sh
  ln -s $SELF /usr/local/sbin/nuvola-install.sh
}

cmd_update() {
  local release=$1 dir previous
  # Following the website: first bring this script up to date, then let the new one do the update.
  if [[ -z $release && -z ${KEEPBOX_SELF_UPDATED:-} ]]; then
    local manifest
    manifest=$(fetch_manifest)
    if [[ $(sha256sum $SELF 2>/dev/null | cut -d' ' -f1) != "$(manifest_get "$manifest" installer_sha256)" ]]; then
      log "Updating the installer first"
      fetch_installer "$manifest" $SELF
      KEEPBOX_SELF_UPDATED=1 exec $SELF update
    fi
  fi
  adopt_former_install
  [[ -f $ENV_FILE ]] || die "not configured yet; use install"
  upgrade_env
  previous=$(readlink -f $CURRENT)
  dir=$(build_release "$release")
  # Units first: they point at $CURRENT, not a release, and after adopting a
  # Nuvola install (or a re-run after a failed adoption) they don't exist yet.
  write_units
  systemctl enable -q keepbox.target keepbox-api keepbox-worker keepbox-web
  enable_updater
  if [[ $(readlink -f "$dir") == "$previous" ]]; then
    log "Already on $(basename "$dir")"
    return
  fi
  log "Switching to $(basename "$dir")"
  systemctl stop keepbox-web keepbox-worker keepbox-api
  ln -sfn "$dir" $CURRENT
  migrate
  # After the build, inside the switch: a Caddy problem never stops an update before it starts.
  refresh_caddyfile || warn "Couldn't refresh the Caddyfile; check: systemctl status caddy"
  systemctl start keepbox.target
  if ! wait_healthy; then
    warn "Rolling back to $(basename "$previous") (database changes stay; they only ever add)"
    systemctl stop keepbox-web keepbox-worker keepbox-api
    ln -sfn "$previous" $CURRENT
    systemctl start keepbox.target
    die "update failed"
  fi
  prune_releases
  log "Updated to $(basename "$dir")"
}

cmd_set_url() {
  local url=${1%/}
  [[ $url == http://* || $url == https://* ]] || die "give a full address, like https://cloud.example.com"
  [[ -f $ENV_FILE ]] || die "not configured yet"
  if [[ -n $BEHIND ]]; then
    grep -q '^KEEPBOX_BEHIND_PROXY=' $ENV_FILE || echo 'KEEPBOX_BEHIND_PROXY=' >>$ENV_FILE
    sed -i -E 's#^KEEPBOX_BEHIND_PROXY=.*#KEEPBOX_BEHIND_PROXY=1#' $ENV_FILE
  else
    BEHIND=$(sed -n 's/^KEEPBOX_BEHIND_PROXY=//p' $ENV_FILE)
  fi
  sed -i -E "s#^PUBLIC_URL=.*#PUBLIC_URL=$url#; s#^OFFICE_URL=.*#OFFICE_URL=$url#" $ENV_FILE
  write_caddyfile "$url"
  if has_office; then configure_office "$url"; fi
  systemctl restart keepbox.target
  log "Keepbox now answers at $url"
  [[ $url == https://* && -z $BEHIND ]] && log "Caddy gets a certificate when $url reaches this container on ports 80 and 443."
  return 0
}

# ---------------------------------------------------------------------------
# The updater (keepbox-updater.service and the daily timer run these as root)
# ---------------------------------------------------------------------------
current_release() { basename "$(readlink -f $CURRENT 2>/dev/null || echo none)"; }

# Newer means a different release that isn't from an earlier day (names start YYYY.MM.DD).
is_newer() { # $1: candidate, $2: current
  [[ $1 != "$2" && ! ${1:0:10} < ${2:0:10} ]]
}

json_str() { local v=${1//\\/\\\\}; v=${v//\"/\\\"}; printf '"%s"' "$v"; }

# status.json, read by the web app: what's installed, what's out, what the updater is doing.
write_status() { # $1: idle|checking|updating|failed, $2: message
  local latest="" published="" checked="" tmp
  if [[ -f $UPDATER_STATE/latest ]]; then
    latest=$(manifest_get $UPDATER_STATE/latest name)
    published=$(manifest_get $UPDATER_STATE/latest published)
    checked=$(date -u -r $UPDATER_STATE/latest +%Y-%m-%dT%H:%M:%SZ)
  fi
  tmp=$(mktemp $UPDATER_STATE/.status.XXXXXX)
  printf '{"state":%s,"message":%s,"at":%s,"current":%s,"latest":%s,"latestPublished":%s,"checkedAt":%s}\n' \
    "$(json_str "$1")" "$(json_str "$2")" "$(json_str "$(date -u +%Y-%m-%dT%H:%M:%SZ)")" \
    "$(json_str "$(current_release)")" "$(json_str "$latest")" "$(json_str "$published")" "$(json_str "$checked")" >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" $UPDATER_STATE/status.json
}

cmd_check_update() {
  install -d -m 0755 $UPDATER_STATE
  local manifest latest current
  manifest=$(fetch_manifest) || return 1
  install -m 0644 "$manifest" $UPDATER_STATE/latest || return 1
  latest=$(manifest_get $UPDATER_STATE/latest name)
  current=$(current_release)
  if is_newer "$latest" "$current"; then
    log "Keepbox $latest is available (this server runs $current)"
    write_status idle "Keepbox $latest is available"
  else
    log "Up to date ($current)"
    write_status idle "Up to date"
  fi
}

run_update_logged() {
  local log=$UPDATER_STATE/update.log
  write_status updating "Updating to $(manifest_get $UPDATER_STATE/latest name)"
  if $SELF update >$log 2>&1; then
    write_status idle "Updated to $(current_release)"
  else
    write_status failed "The update failed; Keepbox is still on $(current_release). See the log."
    return 1
  fi
}

cmd_updater() { # [--scheduled]
  install -d -m 0755 $UPDATER_STATE
  exec 9>$UPDATER_STATE/lock
  flock -n 9 || { log "The updater is already running"; return 0; }
  local scheduled=$1 wanted=""
  # Only whether a request file exists counts, never what's in it.
  if [[ -e $UPDATE_INBOX/now ]]; then wanted=now; fi
  rm -f $UPDATE_INBOX/now $UPDATE_INBOX/check
  write_status checking "Checking for updates"
  if ! cmd_check_update; then
    write_status failed "Couldn't check for updates (is $SITE reachable?)"
    return 1
  fi
  local latest
  latest=$(manifest_get $UPDATER_STATE/latest name)
  if [[ -n $scheduled && -e $UPDATE_INBOX/auto ]]; then wanted=now; fi
  if [[ $wanted == now ]] && is_newer "$latest" "$(current_release)"; then
    run_update_logged
  fi
}

cmd_auto_update() { # on|off
  install -d -o keepbox -g keepbox -m 0750 $UPDATE_INBOX
  case $1 in
    on) install -o keepbox -g keepbox -m 0640 /dev/null $UPDATE_INBOX/auto; log "New releases install by themselves (checked daily)" ;;
    off) rm -f $UPDATE_INBOX/auto; log "New releases wait for you (Admin → Updates, or: keepbox-install.sh update)" ;;
    *) die "auto-update on or off?" ;;
  esac
}

cmd_cleanup_template() {
  log "Cleaning up for a template"
  if [[ $FAMILY == apt ]]; then apt-get clean; rm -rf /var/lib/apt/lists/*; else dnf clean all -q; fi
  rm -rf /tmp/* /var/tmp/* /root/.bash_history /root/keepbox-release*.tar.gz
  rm -rf $DATA/.cache $DATA/.local/share/pnpm/store
  find /var/log -type f -exec truncate -s 0 {} +
  rm -f /etc/ssh/ssh_host_*
  truncate -s 0 /etc/machine-id
  rm -f /var/lib/dbus/machine-id
}

cmd_status() {
  # Read-only and often piped into head: a closed pipe isn't a failure.
  trap - ERR
  set +e +o pipefail
  echo "Release: $(basename "$(readlink -f $CURRENT 2>/dev/null || echo none)")"
  grep -E '^PUBLIC_URL=' $ENV_FILE 2>/dev/null || echo "Not configured yet"
  systemctl --no-pager --lines=0 status keepbox-api keepbox-worker keepbox-web $PG_SERVICE $KV_SERVICE caddy $(has_office && echo coolwsd) | grep -E '●|Active:' || true
}

usage() { sed -n '2,38p' "$([[ -n $SCRIPT && -f $SCRIPT ]] && echo "$SCRIPT" || echo $SELF)" | sed 's/^# \{0,1\}//'; }

main() {
  local cmd=${1:-}
  shift || true
  local release="" url="" firstboot="" scheduled="" arg=""
  while [[ $# -gt 0 ]]; do
    case $1 in
      --release) release=$2; shift 2 ;;
      --url) url=$2; shift 2 ;;
      --firstboot) firstboot=1; shift ;;
      --scheduled) scheduled=1; shift ;;
      --behind-proxy) BEHIND=1; shift ;;
      --no-office) NO_OFFICE=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *)
        [[ $cmd == set-url && -z $url ]] && { url=$1; shift; continue; }
        [[ $cmd == auto-update && -z $arg ]] && { arg=$1; shift; continue; }
        die "unknown option: $1" ;;
    esac
  done
  case $cmd in
    install) cmd_install "$release" "$url" ;;
    prepare) cmd_prepare "$release" ;;
    configure) configure "$url" "$firstboot" ;;
    update) cmd_update "$release" ;;
    check-update) cmd_check_update ;;
    updater) cmd_updater "$scheduled" ;;
    auto-update) cmd_auto_update "$arg" ;;
    set-url) cmd_set_url "$url" ;;
    cleanup-template) cmd_cleanup_template ;;
    status) cmd_status ;;
    *) usage; exit 1 ;;
  esac
}

main "$@"
