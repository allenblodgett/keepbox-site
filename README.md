# keepbox.cloud

The public website for [Keepbox](https://github.com/allenblodgett/keepbox): one static page, no build step.

- `index.html`: the page (styles and the install-tab script are inline).
- `fonts/`: IBM Plex and Instrument Sans (OFL-1.1), self-hosted so visitors' browsers never contact a font service.
- `.htaccess`: sends getkeepbox.com, keepbox.org and www to https://keepbox.cloud, and sets security headers.
- `og.png`: the preview shown when the link is shared.

Deployed to wh1.skyblodgett.com by Plesk's Git deployment: a push to `main` updates the site.
