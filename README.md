# canon-airprint

A Docker print server for a Canon UFRII LT printer (built for the **Canon MF4370dn**): CUPS with
Canon's UFRII LT 5.70 driver, AirPrint for iPhones/iPads, and an optional authentik single sign-on
front end for the CUPS web interface.

The container gets its **own address on the LAN** through a dedicated host NIC and a Docker
**ipvlan** network, so phones see it exactly like a standalone print server (AirPrint over mDNS,
IPP on port 631). Nothing network-specific is stored in this repo: addresses, names and MACs are
arguments to `build.sh` and the host scripts, and reach the container as environment variables.

## Layout

| Path | What it is |
|---|---|
| `build.sh` | Writes `.env` from arguments, builds the image, validates the config, optionally starts it |
| `compose.yml` | The container and its ipvlan network; all values come from `.env` |
| `.env.example` | Every setting, with example values |
| `build/Dockerfile` | Debian 13 slim + CUPS + avahi + Canon driver (repacked, see below) |
| `build/entrypoint.sh` | Renders `cupsd.conf`, creates the queue, writes the AirPrint record, runs dbus/cupsd/avahi |
| `build/templates/` | `cupsd.conf.tmpl` and `airprint.service.tmpl` |
| `build/set-admin-password` | Sets a CUPS admin password inside the container (persisted) |
| `build/healthcheck` | Container health check: CUPS running and the printer published over mDNS (AirPrint) |
| `build/linux-UFRII-drv-v570-us-18.tar.gz` | Canon UFRII LT driver 5.70 (unchanged download from Canon; Canon's license, see [Licenses](#licenses)) |
| `build/canon-driver-LICENSE-EN.txt` | Copy of Canon's driver license, from the archive |
| `LICENSE` | MIT License for this project's own files |
| `host/setup-lan-nic.sh` | netplan config for the dedicated NIC (no host address on it) |
| `host/render-nginx-site.sh`, `host/nginx-site.conf.tmpl` | nginx site: authentik forward auth + injected CUPS login |
| `host/make-cloudadmin.sh` | Creates/rotates the shared `cloudadmin` CUPS login used by nginx |
| `host/authentik-printers-app.py` | Creates the authentik proxy provider + application |
| `tests/` | mDNS check, end-to-end SSO test |

## How it fits together

```
iPhone / PC ──AirPrint (mDNS) + IPP :631──────────────▶ printers container  (PRINTER_IP, ipvlan on lan-print)
                                                            │  CUPS queue ──socket://<printer>:9100──▶ printer
browser ──https──▶ nginx on the Docker host ──auth_request──▶ authentik embedded outpost
                       │ (allowed? add cloudadmin login)
                       └──────────── https://PRINTER_IP:631 ─▶ CUPS web UI
```

- **ipvlan L2**: the container uses the parent NIC's MAC, so the print server's MAC is whatever
  you give that NIC. The container uses a static IP (Docker has no DHCP); a DHCP reservation for
  that MAC and IP keeps the router from handing the address to anything else.
- The Docker host reaches the container through its *other* NIC and the upstream switch/bridge,
  so no macvlan "shim" interface is needed. Ping to the printer address works from everywhere.
- **cupsd.conf is generated at every start** from the template and the environment, so the
  environment is the source of truth (changes made in the web UI's "Edit Configuration File" are
  overwritten on restart; change the template or the variables instead).

## Setup

### 1. Dedicated NIC on the Docker host

Add a second NIC to the Docker host (VM) on the same LAN bridge. `host/setup-lan-nic.sh` is for
hosts that use netplan with systemd-networkd. **Configure netplan before the NIC appears**: some
cloud images DHCP every unconfigured NIC, and if a reservation exists for its MAC the host itself
takes the print server's address:

```sh
sudo host/setup-lan-nic.sh --mac <nic-mac> --name lan-print          # host never takes an address on it
sudo host/setup-lan-nic.sh --mac <nic-mac> --name lan-print --down   # same, but keep the link down for now
```

### 2. Build and start

```sh
./build.sh --ip <printer-server-ip> --subnet <lan-cidr> --gateway <router-ip> --parent lan-print \
           --printer-uri socket://<printer-ip>:9100 \
           --server-alias <web-ui-name> --admin-allow <docker-host-ip> --up
```

`build.sh` with no arguments rebuilds with the existing `.env`. It always validates the rendered
`cupsd.conf` before (re)starting anything. On first start the container creates the queue from the
driver's `CNRCUPSMF4390ZS.ppd`; later starts keep the queue (and its UUID, which AirPrint uses) and
only update the device URI if `PRINTER_URI` changed.

The Dockerfile uses BuildKit features (`RUN --mount`). `build.sh` builds with `docker compose`,
which supports them; a plain `docker build` only works if the buildx plugin is installed.

### 3. Admin password

```sh
ssh -t <user>@<docker-host> sudo docker exec -it printers set-admin-password   # user "admin" by default
```

Needs a real terminal (it prompts twice). Hashes are kept in `data/admin/<user>.hash`; the container
creates one account per hash file at every start, so passwords survive rebuilds.

### 4. Optional: single sign-on for the web UI (authentik + nginx)

```sh
# authentik (run in the authentik compose directory)
docker compose exec -T -e EXTERNAL_HOST=https://<web-ui-name> -e ALLOWED_GROUP="<group>" \
    server ak shell < /path/to/canon-airprint/host/authentik-printers-app.py

# shared CUPS login that nginx injects (random password, never shown)
sudo host/make-cloudadmin.sh
docker compose restart printers

# nginx site
host/render-nginx-site.sh --server-name <web-ui-name> --printer-ip <printer-server-ip> \
    --tls-include snippets/<your-tls>.conf --outpost-url http://127.0.0.1:<authentik-http-port> \
    | sudo tee /etc/nginx/sites-available/<web-ui-name>
sudo ln -s /etc/nginx/sites-available/<web-ui-name> /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
```

Members of the group sign in with SSO and never see a CUPS password prompt; CUPS logs their changes
as `cloudadmin`. Everyone else is refused by authentik. With `--admin-allow <docker-host-ip>`, CUPS
refuses `/admin` from anywhere except that host and the container itself.

## Who can do what

| Action | Who |
|---|---|
| Print, view printers/jobs | anyone on the LAN |
| Cancel jobs | anyone on the LAN (on purpose: people cancel their own jobs from phones) |
| Admin (add/modify printers, set default, pause/resume, server settings) | CUPS admin login, and only from `CUPS_ADMIN_ALLOW` hosts or inside the container |

Port 631 must stay reachable on the LAN: printing and the web UI share it.

## Backup ways in (if authentik or nginx is down)

1. **SSH tunnel through the Docker host** (its address is in `CUPS_ADMIN_ALLOW`):
   `ssh -L 8631:<printer-server-ip>:631 <user>@<docker-host>`, open `https://localhost:8631`
   (self-signed certificate warning) and log in as `admin`.
2. **Shell on the Docker host**: `sudo docker exec printers lpadmin ...`, `cancel`, `cupsenable`,
   `lpstat` … — the local socket is always allowed, no password.

## Operations

- Logs: `docker logs printers` (CUPS errors go to stderr).
- Updates: `./build.sh --update --up` rebuilds from the newest Debian base image and packages
  (a plain rebuild reuses Docker's cache and would not pick up updates). Run it regularly, for example
  from a weekly timer; the image is built locally, so image-update watchers can't track it.
- Test AirPrint discovery from a LAN machine: `python tests/mdns_query.py`.
- Test SSO end to end: `sudo tests/run_sso_test.sh --site https://<web-ui-name> --auth https://<authentik> --group "<group>"`.
- Test a cancel without printing: `docker exec printers lp -H indefinite /usr/share/cups/data/testprint`, then `cancel`.

### Builds, deploys and rollback

| Command | What it does |
|---|---|
| `./build.sh` | Build and check `local/canon-airprint:<UTC yyyymmdd-hhmmss>`; doesn't deploy |
| `./build.sh --up` | Build, then deploy it if it differs from the running build |
| `./build.sh --update --up` | Same, from the newest base image and packages (no Docker cache) |
| `./build.sh --rollback` | Switch back to the previously deployed build |

- Every build gets a dated tag; `local/canon-airprint:current` is the one deployed, and is what
  `compose.yml` runs. A new build whose packages and files are identical to `current` is discarded,
  so a scheduled `--update --up` only redeploys when something actually changed.
- The container is healthy only when CUPS is running **and** avahi publishes the printer
  ("AirPrint <info> @ <host>"), so a build that breaks AirPrint is rolled back too.
- Before swapping, `--up` waits for the print queue to empty (`--queue-wait`, default 900 s). After
  swapping it waits for the container's health check (`--health-timeout`, default 180 s); if the new
  build isn't healthy, it switches back to the previous one automatically, deletes the failed build
  and exits non-zero.
- Successful deploys are recorded in `data/deploy-history`. Rollback always goes to a build that was
  actually deployed, never to one that failed or was only built. The last deployed builds are kept
  (`--keep`, default 3); everything else is removed.

## Driver notes and gotchas

- **Repacked driver**: Canon's `.deb` depends on GTK only for its settings GUI and runs desktop
  setup in `postinst`. The build repacks it without the GTK dependency and with a no-op `postinst`.
- **libxml2** is an undeclared driver dependency (normally pulled in through GTK, which this build
  leaves out). Without it the `rastertoufr2` filter dies with SIGPIPE, the job still shows
  *completed*, and nothing prints. The build fails if any driver binary except the two GUI tools is
  missing a library.
- `cupsfilter --list-filters` misleadingly stops at `pdftops` for this PPD; trust a real print.

## Licenses

This repository contains two kinds of material under different licenses.

**This project's own files: MIT.** Everything except the two Canon files below — the build and
host scripts, Dockerfile, entrypoint, templates, tests and docs — is under the MIT License; see
[LICENSE](LICENSE). (`build/templates/cupsd.conf.tmpl` started from the default `cupsd.conf`
that ships with CUPS, which is under the Apache License 2.0.)

**Canon's printer driver: Canon's license, plus GPL v2 for some parts.**
`build/linux-UFRII-drv-v570-us-18.tar.gz` is Canon's UFRII LT driver 5.70 for Linux, included
**unchanged** as downloaded from Canon so the build is reproducible. It is not covered by the MIT
License. A copy of Canon's license is in
[build/canon-driver-LICENSE-EN.txt](build/canon-driver-LICENSE-EN.txt) (the same text is in the
archive at `Documents/us_eng/LICENSE-EN.txt`). In short:

- Canon's own programs (Schedule 1 in the driver's README: the UFRII filter libraries such as
  `libcanonufr2r`, `cnpdfdrv`, `cnpkbidir`, color profiles and similar) are proprietary. Canon
  grants a personal, non-exclusive license to use, copy and distribute them as part of the driver,
  and anyone who receives them gets them under the same terms. They may not be sold, sublicensed,
  rented or transferred otherwise, may be modified only for your own use, and Canon's copyright
  notices must stay intact.
- Some components (Schedule 2: the PPD files, `cngplp2`, `cnjatool2`, the installer files and
  similar) are under the GNU General Public License v2. Their source code is included in the archive
  (`Sources/cnrdrvcups-lb-5.70-1.18.tar.xz`).

The Dockerfile repacks Canon's `.deb` **at build time** (it drops the GTK dependency and the
desktop `postinst`) for use on your own machine. The repository itself only distributes Canon's
original archive.
