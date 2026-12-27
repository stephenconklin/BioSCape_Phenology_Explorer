# Deploying on Jetstream2

There are two ways to deploy this dashboard. Use only one on a given server.

1. **This repo's own setup**, `deploy/bootstrap.sh`: everything below, up to
   [Deploying with Jetstream2_Dashboard_Deploy](#deploying-with-jetstream2_dashboard_deploy).
2. **The general deployment tool**, Jetstream2_Dashboard_Deploy: that section.

`bootstrap.sh` refuses to run on a server the tool has set up (it looks for
`/etc/dashboard-deploy/proxy.env`), because it would bring back the old
container and nginx site. `--check` still works there.

## This repo's own setup, on a fresh instance

One-command provisioning of the dashboard on a clean Ubuntu instance: Docker,
swap, the app container, an nginx reverse proxy, TLS, a firewall, and the
health sampler.

```bash
git clone https://github.com/stephenconklin/BioSCape_Phenology_Explorer.git
cd BioSCape_Phenology_Explorer
cp deploy/deploy.env.example deploy/deploy.env
${EDITOR:-nano} deploy/deploy.env          # at minimum, check DATA_ROOT
sudo ./deploy/bootstrap.sh
```

The script is **idempotent** — re-running it is the normal way to apply a
config change. Every step detects existing state and skips.

---

## What it does not do: the data

The datacubes are tens of GB and are **not** provisioned by the script. It
verifies `DATA_ROOT` and stops with instructions if the directory is missing
or contains no `.nc` / `.npz` / `.zarr` files, rather than starting an app that
would fail on every interaction.

On a fresh instance, before running bootstrap:

1. Create/attach a volume in the Jetstream2 web console (Exosphere). Allow
   ~30GB; the current dataset is ~20GB.
2. Confirm the mount: `lsblk && df -h /media/volume/*`
3. Copy the data in — datacubes, `*_pixel_metrics.nc`, and the basemap `.npz`
   caches:
   ```bash
   rsync -avh --progress \
     /path/to/phenology_data/ \
     exouser@<NEW_IP>:/media/volume/Bioscape_Dashboard_Data/phenology_data/
   ```
4. Set `DATA_ROOT` in `deploy/deploy.env` if the path differs.

Regenerating rather than copying the derived files is also viable — see
`tools/cache_basemaps.py` and `tools/pixel_phenology_extract.py` — but it is
substantially slower than an rsync.

---

## Running this on an instance that is already deployed

This script assumes a *fresh* instance. On a host already running the
dashboard, `APP_DIR` **must** point at the existing checkout:

```ini
APP_DIR="/home/exouser/bioscape_phenology_explorer"   # the real path
```

Otherwise the script clones a second copy, starts a second container against
the same data, and then fails at the nginx step because the original container
still holds port 80. Bootstrap detects this and refuses — it compares the
`com.docker.compose.project.working_dir` label of any running dashboard
container against `APP_DIR` — but set the path correctly rather than relying
on the guard.

With `APP_DIR` pointed at the existing checkout, the script **adopts** the
deployment: it pulls, rewrites the compose `.env` to bind loopback, recreates
the container (which frees port 80), then installs nginx in front. Expect
**~2-4 minutes of downtime** during the rebuild and cutover.

Two prerequisites:

- The checkout must have **no uncommitted changes** — the script stops if
  `git status --porcelain` is non-empty, since `--ff-only` would otherwise
  fail after the compose config had already been rewritten.
- Port 80 must end up free before the nginx step. The recreate handles this
  automatically; the script verifies it and stops with instructions if not.

**Rollback:** set `APP_BIND=0.0.0.0:80` in `<APP_DIR>/.env`, run
`docker compose --project-directory <APP_DIR> up -d`, then
`sudo systemctl stop nginx`.

### Near-zero-downtime variant

If an adoption cannot afford the 2-4 minute gap, stage nginx on a spare port
and validate it fully before port 80 moves. Docker allows several published
ports for one container port, so the loopback binding can be added *before*
the public one is removed:

1. In `<APP_DIR>/.env`, keep the app on `0.0.0.0:80` but add a second
   publication by hand in `docker-compose.override.yml`:
   ```yaml
   services:
     dashboard:
       ports:
         - "80:8050"
         - "127.0.0.1:8050:8050"
   ```
   `docker compose up -d` — both now serve.
2. Install nginx, render the config from
   `deploy/nginx/phenology.conf.template`, and change its `listen 80;` to
   `listen 8080;`. Reload, then exercise the app end to end through
   `http://<IP>:8080/` — click a pixel, cycle every chart tab, change metric
   and opacity — while watching `/var/log/nginx/phenology.error.log`. Dash
   callback POSTs to `/_dash-update-component` are the traffic that matters.
3. Only once that is clean: drop the `80:8050` publication, `docker compose
   up -d`, set `listen 80;`, reload nginx.
4. Remove the hand-written `ports:` block and re-run `bootstrap.sh` so the
   generated override is authoritative again.

Slower and fiddlier than adoption, and it leaves hand-edited state that the
next bootstrap run overwrites — worth it only when downtime genuinely cannot
be scheduled.

## Instance sizing

Baseline is `m3.small` (2 vCPU, 6GB RAM, 20GB root), which is what production
runs on. Two constraints are worth knowing before choosing smaller:

- **RAM.** `mem_limit` defaults to `5g`, leaving ~1GB for the host. Below 6GB
  total, lower `MEM_LIMIT` in `deploy.env` — an uncapped container lets the
  *host* kernel pick an OOM victim, which could be sshd.
- **Root disk.** 20GB is tight: the Jetstream2 base image alone (desktop,
  NVIDIA driver, two kernel lines) uses ~17.5GB, and production filled to 100%
  on 2026-09-25 when an unattended kernel install ran out of room. The script
  caps journald at 200M and installs a weekly cleanup (`housekeeping.sh`, Sun
  03:30) that finishes half-configured packages, autoremoves old kernels, and
  clears the apt cache, disabled snap revisions and unused Docker images/cache.

---

## Modes

| Command | Effect |
|---|---|
| `sudo ./deploy/bootstrap.sh` | Full provision — host packages, Docker, swap, app, nginx, TLS, ufw, sampler |
| `sudo ./deploy/bootstrap.sh --app-only` | Pull, rebuild, restart, wait for healthy. Skips all host setup. The routine redeploy. |
| `sudo ./deploy/bootstrap.sh --check` | Read-only status snapshot; changes nothing |

---

## TLS

Let's Encrypt **cannot issue a certificate for a bare IP address**. TLS
therefore requires a DNS name pointed at the instance's floating IP:

```ini
SERVER_NAME="phenology.example.org"
CERTBOT_EMAIL="you@example.org"
```

With `SERVER_NAME` empty, or set to an IP, the script warns and serves plain
HTTP — everything else still works. Add the name later and re-run bootstrap to
obtain a certificate; nothing else needs changing.

---

## What the deployment looks like when finished

```
internet ─→ nginx (host, :80/:443, TLS, rate limiting, gzip)
          → 127.0.0.1:8050 → gunicorn container
                              ├─ 2 workers x 8 gthread threads
                              ├─ mem_limit 5g, log caps
                              ├─ /data mounted read-only
                              └─ healthcheck → autoheal sidecar
```

**gunicorn is never published to the internet.** `bootstrap.sh` writes
`APP_BIND=127.0.0.1:8050` into the compose `.env`, so the container publishes
only on loopback and nginx is the sole public listener. This is the core fix
for the 2026-07-30 incident — see `CLAUDE.md`. Verify after any change:

```bash
sudo ss -tlnp | grep -E ':80|:8050'
# nginx on 0.0.0.0:80, docker-proxy on 127.0.0.1:8050 ONLY.
# Any 0.0.0.0:8050 means gunicorn is publicly exposed.
```

---

## Generated vs. committed files

The script never edits tracked files, so `git pull` never conflicts:

| Path | Tracked | Purpose |
|---|---|---|
| `deploy/deploy.env` | no (gitignored) | Your host-specific config |
| `<APP_DIR>/.env` | no | `APP_BIND`, `VI_DATACUBE_ROOT` — read automatically by compose |
| `<APP_DIR>/docker-compose.override.yml` | no | `DATA_ROOT` bind mount and `MEM_LIMIT` |
| `/etc/nginx/sites-available/phenology` | no | Rendered from `deploy/nginx/*.template` |

Edit `deploy/nginx/phenology.conf.template` rather than the installed nginx
config — the next bootstrap run overwrites the installed copy.

---

## Firewall warning

`ENABLE_UFW="yes"` activates ufw, which then refuses everything inbound except:

- SSH and nginx (ports 22, 80 and 443), from anywhere
- port 5901, from Docker's private addresses (`172.16.0.0/12`) only. This is the
  web desktop's VNC server; Guacamole connects to it from a container. It stays
  closed to the internet, and without the rule the web desktop doesn't open.

**Confirm SSH
access from a second terminal before closing the one that ran the script.** A
firewall mistake on a remote instance is otherwise unrecoverable without
console access (Jetstream2 does provide web console access via Exosphere, but
avoid needing it).

---

## After deployment

The health sampler runs every 2 minutes into `~/dashboard-watch/health.log`,
recording which container it looked at, memory, CPU, container health, disk, **established connection
counts**, and a `/health` probe. The connection census is there deliberately:
the 2026-07-30 hang was invisible to every resource metric, and connection
count is what distinguishes request-slot starvation from other failures.

```bash
sudo ./deploy/bootstrap.sh --check
grep -B25 'http=000\|health=unhealthy' ~/dashboard-watch/health.log | tail -60
docker logs $(docker ps -qf name=autoheal) --tail 30
sudo tail -f /var/log/nginx/phenology.error.log
```

The log self-truncates at 10MB (keeping the last 5000 lines), since it writes
720 times a day onto a disk that has reached 100%. It also writes a
`DISK WARNING` line once root passes 95%:

```bash
grep 'DISK WARNING' ~/dashboard-watch/health.log | tail
cat /var/log/phenology-housekeeping.log          # weekly: freed / free / used%
sudo /usr/local/sbin/phenology-housekeeping      # run the cleanup now
```

Kernels are not removed while they are running, and this host is not set to
reboot automatically, so reboot occasionally (after `--check` shows
`System restart required`, or `cat /var/run/reboot-required`) to let the
weekly autoremove drop the old ones.

---

## Deploying with Jetstream2_Dashboard_Deploy

The tool builds its own image and ignores this repo's `Dockerfile`,
`docker-compose.yml` and `deploy/nginx/`. On a server it has set up, publish or
update the app with:

```bash
DATA_DIR=/media/volume/Bioscape_Dashboard_Data/phenology_data \
  /path/to/Jetstream2_Dashboard_Deploy/deploy/build_and_run.sh /path/to/BioSCape_Phenology_Explorer
```

What differs from the setup above:

| | `bootstrap.sh` | Jetstream2_Dashboard_Deploy |
|---|---|---|
| Container | `<checkout folder>-dashboard-1` | `dashboard-app` |
| Address behind nginx | `127.0.0.1:8050` | `127.0.0.1:8080` |
| Data | `/data`, read-only, through `VI_DATACUBE_ROOT` | `/app/data`, writable, through `DATA_DIR`. The app never writes to it. |
| Workers, preload, recycling | `Dockerfile` | `gunicorn.conf.py` (the same values) |
| Request timeout | 120 s | 300 s |
| Memory limit | 5 GB | none until you set it; **required step** below |
| Health check | `/health` | `/` |
| nginx site and logs | `phenology`, `/var/log/nginx/phenology.*.log` | `dashboard`, `/var/log/nginx/dashboard.*.log` |

**Memory limit: required after every publish.** The tool doesn't set one, and each
publish makes a new container without it. (Restarts and reboots keep it.)

```bash
docker update --memory 5g --memory-swap 7g dashboard-app
docker inspect dashboard-app --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}'
# expect: 5368709120 7516192768
```

`--memory-swap` is memory and swap together, so this allows 5 GB plus 2 GB of
swap. While a new version runs beside another one on the same server, use
`--memory 3g --memory-swap 4g` instead.

**Slow visitors.** The tool's nginx passes responses straight through and allows
128 connections per address, so slow visitors can hold the app's 16 threads. Set
`CONN_LIMIT="24"` in the tool's `deploy/deploy.env`, the value used here, and
re-run its `bootstrap.sh`.

**Health sampler.** `health-sample.sh` finds the tool's container by itself.
The tool doesn't install it, so on a new server copy it and add the cron line:

```bash
mkdir -p ~/dashboard-watch
install -m 0755 deploy/health-sample.sh ~/dashboard-watch/sample.sh
(crontab -l 2>/dev/null; echo "*/2 * * * * $HOME/dashboard-watch/sample.sh") | crontab -
```

Set `DASHBOARD_CONTAINER=<name>` on that line to watch a particular container.

---

## Related documents

- `CLAUDE.md` — the 2026-07-30 incident write-up, the reasoning behind each
  gunicorn flag, and what to check if the hang ever recurs.

The phased migration plan that preceded this kit (`docs/nginx-deployment-plan.md`)
was executed on 2026-07-30 and removed — it carried a second copy of the nginx
config, which would have drifted from `deploy/nginx/phenology.conf.template`.
Its one unique technique, the staged 8080 cutover, is preserved above. Recover
the original with `git log --diff-filter=D -- docs/nginx-deployment-plan.md`.
