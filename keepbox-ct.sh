#!/usr/bin/env bash
# Creates a Keepbox container on a Proxmox VE host (run on the host, as root).
#
#   keepbox-ct.sh [options]                  a ready-to-use container with the latest release
#   keepbox-ct.sh --make-template [options]  a container template for the GUI
#
# Straight from the website:
#   curl -fsSLO https://keepbox.cloud/keepbox-ct.sh && bash keepbox-ct.sh --url https://files.example.com
#
# Options (defaults in brackets):
#   --release FILE|URL     a release tarball from deploy/release.sh [the latest from keepbox.cloud]
#   --ctid N               container ID [next free]
#   --hostname NAME        [keepbox]
#   --storage ID           storage for the container's disk [local-lvm]
#   --disk GB              system disk size [20]
#   --cores N              [4]
#   --memory MB            [6144] (Keepbox, PostgreSQL, face recognition and the office server)
#   --swap MB              [1024]
#   --bridge NAME          [vmbr0]
#   --ip dhcp|CIDR         [dhcp]
#   --gw ADDRESS           gateway, with a static --ip
#   --vlan TAG             VLAN tag on the bridge
#   --data-size GB         give file storage its own volume of this size on --data-storage
#   --data-storage ID      [same as --storage]
#   --data-path PATH       or use a folder on the host (bind mount); see README for ownership
#   --url URL              Keepbox's address [http://<container IP>]; https://… gets a certificate
#   --behind-proxy         another reverse proxy in front terminates TLS for --url (forward to port 80)
#   --template-storage ID  where the Debian template is, and where --make-template saves [local]
#   --make-template        build a template instead of a container
set -Eeuo pipefail

log() { printf '\033[1;32m==>\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31merror:\033[0m %s\n' "$*" >&2
  exit 1
}
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SITE=${KEEPBOX_SITE:-https://keepbox.cloud}
# The key releases are signed with (as in keepbox-install.sh).
RELEASE_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINxj6+cyeZm/4zpKCpVnaw8J9PVpgj3O5TvSIFyiQTvs"
# Next to this script in a release (dist/), or in deploy/linux in a checkout;
# otherwise it comes from the website.
INSTALLER=$HERE/keepbox-install.sh
[[ -f $INSTALLER ]] || INSTALLER=$HERE/../linux/keepbox-install.sh

release="" ctid="" hostname=keepbox storage=local-lvm disk=20 cores=4 memory=6144 swap=1024
bridge=vmbr0 ip=dhcp gw="" vlan="" data_size="" data_storage="" data_path="" url=""
template_storage=local make_template="" behind=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --release) release=$2; shift 2 ;;
    --ctid) ctid=$2; shift 2 ;;
    --hostname) hostname=$2; shift 2 ;;
    --storage) storage=$2; shift 2 ;;
    --disk) disk=$2; shift 2 ;;
    --cores) cores=$2; shift 2 ;;
    --memory) memory=$2; shift 2 ;;
    --swap) swap=$2; shift 2 ;;
    --bridge) bridge=$2; shift 2 ;;
    --ip) ip=$2; shift 2 ;;
    --gw) gw=$2; shift 2 ;;
    --vlan) vlan=$2; shift 2 ;;
    --data-size) data_size=$2; shift 2 ;;
    --data-storage) data_storage=$2; shift 2 ;;
    --data-path) data_path=$2; shift 2 ;;
    --url) url=$2; shift 2 ;;
    --template-storage) template_storage=$2; shift 2 ;;
    --make-template) make_template=1; shift ;;
    --behind-proxy) behind=1; shift ;;
    -h | --help) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox VE host"
command -v pct >/dev/null && command -v pveam >/dev/null || die "this isn't a Proxmox VE host (no pct/pveam)"
[[ -z $data_size || -z $data_path ]] || die "use --data-size or --data-path, not both"

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

# The installer from the website, checked against the signed release list.
if [[ ! -f $INSTALLER ]]; then
  log "Fetching the installer from $SITE"
  curl -fsSL -o "$workdir/latest" "$SITE/releases/latest"
  curl -fsSL -o "$workdir/latest.sig" "$SITE/releases/latest.sig"
  echo "release@keepbox.cloud namespaces=\"keepbox-release\" $RELEASE_KEY" >"$workdir/allowed"
  ssh-keygen -Y verify -f "$workdir/allowed" -I release@keepbox.cloud -n keepbox-release \
    -s "$workdir/latest.sig" <"$workdir/latest" >/dev/null 2>&1 || die "the release list at $SITE has a bad signature"
  curl -fsSL -o "$workdir/keepbox-install.sh" "$SITE/install.sh"
  [[ $(sha256sum "$workdir/keepbox-install.sh" | cut -d' ' -f1) == "$(sed -n 's/^installer_sha256=//p' "$workdir/latest")" ]] ||
    die "install.sh on $SITE doesn't match its signed checksum"
  INSTALLER=$workdir/keepbox-install.sh
fi

# A release given here: copy it into the container. Without one, the
# installer in the container fetches the latest and checks its signature.
version=""
if [[ $release == http://* || $release == https://* ]]; then
  log "Downloading $release"
  curl -fL --progress-bar -o "$workdir/release.tar.gz" "$release"
  release=$workdir/release.tar.gz
fi
if [[ -n $release ]]; then
  [[ -f $release ]] || die "release not found: $release"
  version=$(tar -xzOf "$release" keepbox/RELEASE | head -1)
  [[ $version =~ ^[A-Za-z0-9._-]+$ ]] || die "not a Keepbox release: $release"
fi

# The newest Debian 13 standard template.
log "Finding the Debian 13 template"
pveam update >/dev/null || true
# pveam lists every architecture (amd64 and arm64 side by side), so pick this host's.
arch=$(dpkg --print-architecture)
debian=$(pveam available --section system | awk '{print $2}' | grep -E "^debian-13-standard_.*_${arch}\\.tar\\." | sort -V | tail -1)
[[ -n $debian ]] || die "no Debian 13 $arch template available (pveam available --section system)"
if ! pveam list "$template_storage" | grep -q "$debian"; then
  log "Downloading $debian"
  pveam download "$template_storage" "$debian"
fi

[[ -n $ctid ]] || ctid=$(pvesh get /cluster/nextid)
[[ -n $make_template ]] && hostname=keepbox-template
net="name=eth0,bridge=$bridge,ip=$ip"
[[ -n $gw ]] && net+=",gw=$gw"
[[ -n $vlan ]] && net+=",tag=$vlan"

args=(
  "$template_storage:vztmpl/$debian"
  --hostname "$hostname"
  --cores "$cores" --memory "$memory" --swap "$swap"
  --rootfs "$storage:$disk"
  --net0 "$net"
  --ostype debian
  --features nesting=1
  --tags keepbox
)
if [[ -n $make_template ]]; then
  # Built privileged so its files are packed with the container's own owners;
  # containers made from the template can (and should) be unprivileged.
  args+=(--unprivileged 0)
else
  args+=(--unprivileged 1 --onboot 1)
  if [[ -n $data_size ]]; then
    args+=(--mp0 "${data_storage:-$storage}:$data_size,mp=/var/lib/keepbox/storage,backup=1")
  elif [[ -n $data_path ]]; then
    [[ -d $data_path ]] || die "--data-path $data_path doesn't exist on this host"
    args+=(--mp0 "$data_path,mp=/var/lib/keepbox/storage")
  fi
fi

log "Creating container $ctid"
pct create "$ctid" "${args[@]}"
pct start "$ctid"

log "Waiting for the network"
for _ in $(seq 1 60); do
  pct exec "$ctid" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
  sleep 2
done
pct exec "$ctid" -- getent hosts deb.debian.org >/dev/null || die "container $ctid has no network (check --bridge/--ip)"

pct push "$ctid" "$INSTALLER" /usr/local/sbin/keepbox-install.sh --perms 0755
release_arg=()
if [[ -n $release ]]; then
  pct push "$ctid" "$release" /root/keepbox-release.tar.gz
  release_arg=(--release /root/keepbox-release.tar.gz)
fi
installed_version() { pct exec "$ctid" -- sh -c 'basename "$(readlink -f /opt/keepbox/current)"'; }

if [[ -n $make_template ]]; then
  pct exec "$ctid" -- /usr/local/sbin/keepbox-install.sh prepare "${release_arg[@]}"
  version=$(installed_version)
  pct exec "$ctid" -- /usr/local/sbin/keepbox-install.sh cleanup-template
  pct stop "$ctid"
  out_dir=$(dirname "$(pvesm path "$template_storage:vztmpl/$debian")")
  out=$out_dir/keepbox-${version}_debian-13_${arch}.tar.zst
  log "Packing the template"
  pct mount "$ctid" >/dev/null
  rootfs=/var/lib/lxc/$ctid/rootfs
  [[ -d $rootfs/etc ]] || die "couldn't mount container $ctid"
  tar --zstd --numeric-owner --xattrs --acls -cpf "$out" -C "$rootfs" .
  pct unmount "$ctid"
  pct destroy "$ctid"
  log "Template saved: $template_storage:vztmpl/$(basename "$out")"
  cat <<EOF

Create containers from it in the web UI (Create CT → Template), or:

  pct create <ctid> $template_storage:vztmpl/$(basename "$out") \\
    --unprivileged 1 --features nesting=1 --cores 4 --memory 6144 --swap 1024 \\
    --rootfs local-lvm:20 --net0 name=eth0,bridge=vmbr0,ip=dhcp --onboot 1

Keep "Unprivileged" and "Nesting" on. On first boot it creates its secrets and
database and starts; open http://<container IP>/setup to finish.
EOF
  exit 0
fi

pct exec "$ctid" -- /usr/local/sbin/keepbox-install.sh install "${release_arg[@]}" ${url:+--url "$url"} ${behind:+--behind-proxy}
version=$(installed_version)
pct exec "$ctid" -- rm -f /root/keepbox-release.tar.gz
address=$(pct exec "$ctid" -- sh -c '. /etc/keepbox/keepbox.env; echo $PUBLIC_URL')
cat <<EOF

Keepbox $version is running in container $ctid.
  Finish setup:  $address/setup
  Updates:       Admin → Updates in Keepbox, or
                 pct exec $ctid -- /usr/local/sbin/keepbox-install.sh update
  Status:        pct exec $ctid -- /usr/local/sbin/keepbox-install.sh status
EOF
