# NullSpace

Personal multi-service platform running on Docker with Traefik as a reverse proxy. Hosts a custom AI agent (DogeClaw), monitoring, error tracking, and management tools.

## Architecture

```
                              Internet
                                 │
                          ┌──────┴──────┐
                          │   Traefik   │  :80 → :443 (HTTPS + Let's Encrypt)
                          └──────┬──────┘
                                 │
   ┌─────────┬─────────┬─────────┼──────────┬─────────┬──────────┐
   │         │         │         │          │         │          │
┌──┴───┐  ┌──┴───┐  ┌──┴────┐ ┌─┴────┐ ┌───┴────┐ ┌──┴─────┐ ┌──┴──────┐
│Admin │  │Main  │  │DogeClaw│ │Status│ │Errors  │ │Traefik │ │Portainer│
│Panel │  │Site  │  │(agent) │ │(Kuma)│ │(Glitch)│ │Dashbrd │ │         │
└──────┘  └──────┘  └───┬────┘ └──────┘ └────────┘ └────────┘ └─────────┘
                        │
                        ▼  (Docker DNS)
                  ┌─────────────────────────────────────┐
                  │  Internal network                    │
                  │  ┌──────────┐ ┌───────┐ ┌────────┐  │
                  │  │PostgreSQL│ │ Redis │ │ Ollama │  │
                  │  └──────────┘ └───────┘ └────────┘  │
                  │                          (on-demand) │
                  └─────────────────────────────────────┘
```

## Services

All public hostnames derive from `${DOMAIN}` in `.env` (default `datenflow.de`). Routing is **subdomain-only**: the apex 301-redirects to `www.${DOMAIN}`.

### Apps
| Service | URL | Description |
|---------|-----|-------------|
| Main Site | `www.${DOMAIN}` | Landing page (apex redirects here) |
| Portfolio | `ashraf.${DOMAIN}` | Personal portfolio (Symfony, own `/admin` login) |
| DogeClaw | `dogeclaw.${DOMAIN}` | AI agent (web UI + Telegram + cron + tools) |
| Mockingbird | `mockingbird.${DOMAIN}` | Social-media post scheduler (Next.js, own OAuth login) |
| Ollama | (internal only) | Local LLM server — manual start |

### Infrastructure
| Service | URL | Description |
|---------|-----|-------------|
| Admin Panel | `admin.${DOMAIN}` | Dashboard linking all services (basic auth) |
| Traefik | `traefik.${DOMAIN}` | Reverse proxy dashboard (basic auth) |
| Portainer | `portainer.${DOMAIN}` | Docker management UI |
| Garage Web Admin | `garage.${DOMAIN}` | Garage's built-in UI for buckets, keys and the cluster (login with the admin token, see [Object storage](#object-storage-garage)) |

### Monitoring
| Service | URL | Description |
|---------|-----|-------------|
| Uptime Kuma | `status.${DOMAIN}` | Uptime monitoring & status page |
| GlitchTip | `errors.${DOMAIN}` | Sentry-compatible error tracking |
| GoAccess | `admin.${DOMAIN}/traffic/` | Live traffic analytics for every site, from Traefik's access log |

GlitchTip has one project per app (`dogeclaw`, `telebot`, `mockingbird`, `datenflow`, `portfolio`). Each app reads its DSN from `SENTRY_DSN`, which compose fills from the matching `<APP>_SENTRY_DSN` in `.env`; leave a value empty to disable reporting for that app. Use the internal host form (`http://<key>@glitchtip:8000/<id>`) so events stay on the Docker network.

GoAccess reads Traefik's access log and writes its report into the admin panel (same basic auth); the page gets live updates over a WebSocket at `admin.${DOMAIN}/traffic-ws`. IPs are anonymized before they are stored, and stats are kept for 90 days in the `goaccess_data` volume. Traefik's raw log keeps full IPs and never rotates itself, so `bin/clear-access-log.sh` clears it daily from the host's root crontab. It stops GoAccess, truncates the log and starts GoAccess again (if the log were cleared while GoAccess runs, it would stop counting); if GoAccess can't be stopped, the log is left alone and the script exits non-zero. The raw log then never holds more than a day of full IPs:

```bash
sudo crontab -e
# add: 0 4 * * * /opt/NullSpace/bin/clear-access-log.sh >> /var/log/nullspace-access-log.log 2>&1
```

Public sign-up is off (`ENABLE_USER_REGISTRATION=False`, `ENABLE_ORGANIZATION_CREATION=False`): `errors.${DOMAIN}` is reachable from the internet and the apps need no account to send events. Existing accounts and invites keep working. On a fresh install, create the first user with `docker exec -it glitchtip ./manage.py createsuperuser`, then invite others from the organization settings.

### Shared (internal)
| Service | Description |
|---------|-------------|
| PostgreSQL 16 | Shared database |
| Redis 7 | Shared cache/queue |

## Object storage (Garage)

[Garage](https://garagehq.deuxfleurs.fr/) is a small S3-compatible object store. Apps use it for files they keep for a limited time, for example uploaded media that a social network fetches later. It runs as one node with one copy of each file (`services/garage/garage.toml`).

```
TikTok / Instagram ──▶ mockingbird.${DOMAIN}/media/<id>.<ext> ──▶ app
app ──S3 (key from .env)──▶ garage:3900 ──▶ garage_data volume
garage-init ──admin API, on every `up`──▶ buckets, keys, quotas, lifecycle rules
```

### Buckets

`scripts/garage-buckets.json` lists the buckets. `garage-init` applies the list on every `docker compose up`, like `postgres-init` for databases:

```json
{ "bucket": "mockingbird-media", "keyEnv": "MOCKINGBIRD_S3", "expireDays": 7, "maxSizeGiB": 50 }
```

For each entry it creates the bucket, imports the key from `<keyEnv>_ACCESS_KEY_ID` / `<keyEnv>_SECRET_ACCESS_KEY` in `.env`, gives that key read and write access to the bucket, sets the size quota and the lifecycle rules: files are deleted `expireDays` after upload (leave it out to keep them), unfinished multipart uploads after one day. Removing an entry does not delete its bucket or key.

**Add a bucket:**
1. Add an entry to `scripts/garage-buckets.json`.
2. Generate the key into `.env`: `<APP>_S3_ACCESS_KEY_ID=GK$(openssl rand -hex 12)` and `<APP>_S3_SECRET_ACCESS_KEY=$(openssl rand -hex 32)`.
3. Pass both to `garage-init` and to the app in `docker-compose.yml`.
4. Redeploy.

### Client settings

| Setting | Value |
|---------|-------|
| Endpoint | `http://garage:3900`, inside the Docker network only |
| Region | `garage` |
| Addressing | path-style (`forcePathStyle: true` in the AWS JS SDK) |
| Credentials | the app's `<APP>_S3_ACCESS_KEY_ID` / `<APP>_S3_SECRET_ACCESS_KEY` |

The S3 port has no public route. An app takes uploads and serves files through its own routes, so it decides who may upload, and links point to its own domain. Mockingbird does this at `mockingbird.${DOMAIN}/media/<id>.<ext>` (TikTok only pulls from verified domains).

### Administration

`https://garage.${DOMAIN}` (dev: `http://garage.localhost:8000`) opens Garage's built-in web UI. Log in with `GARAGE_ADMIN_TOKEN` from `.env`, or create a token with fewer rights and an expiry date on its *Admin tokens* page. The UI has no basic auth in front, because it sends the token as `Authorization: Bearer` and the browser then sends no basic auth credentials. The token is the only protection, so keep it long and random. The metrics endpoint requires a token (`metrics_require_token` in `services/garage/garage.toml`).

On the server: `docker exec garage /garage <command>`, for example `bucket list`, `bucket info mockingbird-media`, `key list`.

Change buckets through `scripts/garage-buckets.json`, not in the UI or the CLI, so the next deploy keeps the change: `garage-init` sets quota, lifecycle rules and key permissions again on every `up`.

Limits to know:
- One node, one copy. The volumes are not backed up (see [Backups](#backups)); use Garage only for files that may be lost.
- A lifecycle rule deletes a file after `expireDays` even if the app still refers to it.
- A key's secret can't change. To rotate one, delete the key (`docker exec garage /garage key delete --yes <key id>`), put the new secret in `.env` and redeploy; `garage-init` stops with that hint if the secrets differ.

## DogeClaw Agent

A custom Node.js AI agent with a web UI and Telegram integration. Multi-agent, multi-model, tool-driven.

**Source lives in its own repo:** [github.com/ashrafbeshtawi/dogeclaw](https://github.com/ashrafbeshtawi/dogeclaw). NullSpace consumes it as two prebuilt images from GHCR:
- `ghcr.io/ashrafbeshtawi/dogeclaw` — the agent
- `ghcr.io/ashrafbeshtawi/dogeclaw-migrations` — Flyway with the agent's schema baked in

Both pinned to the `1.0` tag in `docker-compose.yml`. Bump that pin to roll a new dogeclaw version into NullSpace.

### Features
- Web UI with streaming chat, live thinking display, collapsible tool calls, image/audio upload
- Multi-bot Telegram (immediate or periodic response modes, voice transcription, image forwarding)
- Multi-agent + multi-model (Ollama, OpenRouter, Google Gemini), DB-backed skills system
- Built-in tools: shell exec, file ops, cron, PostgreSQL queries, web search/fetch/research, MCP bridge

### Admin UI

Visit `dogeclaw.${DOMAIN}/admin` to manage **Models**, **Agents**, **Skills**, and **Channels** (Telegram bots; webhooks auto-registered). All changes hot-reload — no restart.

### Database isolation

DogeClaw uses two PostgreSQL roles:
- **Admin role** — full CRUD on dogeclaw config tables
- **Agent role** (`dogeclaw`) — restricted SELECT on config tables; can manage its own working tables

Both the role and the schema are created by the `dogeclaw-migrations` image when the stack first starts — NullSpace doesn't manage any of that itself anymore.

## Setup

### 1. Clone and configure

```bash
git clone <repo-url> /opt/NullSpace
cd /opt/NullSpace
cp .env.example .env
```

### 2. Generate basic auth password hash (for Traefik dashboard, Portainer, etc.)

```bash
# Install htpasswd if needed: apt install apache2-utils
echo $(htpasswd -nB admin) | sed -e s/\$/\$\$/g
```

Paste the output as `BASIC_AUTH_USERS` in `.env`.

### 3. Fill in `.env`

- `DOMAIN` — public domain; everything else (Host rules, GlitchTip URL, DogeClaw webhook, from-email) is derived from it
- `DB_USER`, `DB_PASSWORD`, `DB_NAME` — Postgres credentials
- `BASIC_AUTH_USERS` — the bcrypt hash from above
- `GLITCHTIP_SECRET_KEY` — `openssl rand -hex 32`
- `DOGECLAW_WEB_USER`, `DOGECLAW_WEB_PASSWORD` — DogeClaw login
- `DOGECLAW_WEB_SECRET` — `openssl rand -hex 32`
- `PORTFOLIO_APP_SECRET`, `PORTFOLIO_ADMIN_PASSWORD`, `DATENFLOW_APP_SECRET`, `DATENFLOW_ADMIN_PASSWORD` — required; compose has no fallbacks for these or for the two DogeClaw values above, and the apps refuse empty ones
- `DOGECLAW_ADMIN_DATABASE_URL` — full-access connection string
- `DOGECLAW_DATABASE_URL` — restricted connection string (use `dogeclaw` user in prod)
- `DOGECLAW_TELEGRAM_MODE` — `polling` (dev) or `webhook` (prod)
- `GARAGE_RPC_SECRET` (`openssl rand -hex 32`), `GARAGE_ADMIN_TOKEN` (`openssl rand -base64 32`) and one key pair per bucket, e.g. `MOCKINGBIRD_S3_ACCESS_KEY_ID` / `MOCKINGBIRD_S3_SECRET_ACCESS_KEY` — required; see [Object storage](#object-storage-garage) for the key formats

### 4. DNS

Set these A records:

| Type | Host | Value |
|------|------|-------|
| A | `@` | Server IP |
| A | `*` | Server IP |

### 5. Start

```bash
docker compose up --build -d
```

This starts everything except Ollama (which is on-demand).

### 6. Open

- Admin dashboard: `https://admin.${DOMAIN}`
- DogeClaw: `https://dogeclaw.${DOMAIN}` → log in → `/admin` to add models, agents, channels, skills

## Ollama (Local LLM)

Ollama runs in a separate container and is **not started by default** — it loads multi-GB model weights into RAM, so we only spin it up when needed. DogeClaw works fine without it using cloud models (Google Gemini, OpenRouter).

### Start Ollama

```bash
docker compose --profile manual up -d ollama
```

On first start it pulls the default model (`gemma4:e2b`, override with `OLLAMA_DEFAULT_MODEL` in `.env`). Subsequent starts are fast — model weights are cached in the `ollama_data` volume.

DogeClaw reaches it via Docker DNS at `http://ollama:11434`. In the admin UI, add an Ollama model with that base URL.

### Stop Ollama

```bash
docker compose stop ollama
```

Frees the RAM. Model weights stay in the volume.

### Pull additional models

```bash
docker exec ollama ollama pull qwen3:8b
docker exec ollama ollama pull llama3.1:8b
```

Then register them in DogeClaw admin (Models → New Model).

## Local Development

```bash
docker compose up --build
```

Add to `/etc/hosts`:
```
127.0.0.1  localhost
127.0.0.1  dogeclaw.localhost
127.0.0.1  admin.localhost
127.0.0.1  traefik.localhost
127.0.0.1  portainer.localhost
127.0.0.1  status.localhost
127.0.0.1  errors.localhost
127.0.0.1  mockingbird.localhost
127.0.0.1  garage.localhost
```

Services run on `*.localhost:8000` (HTTP, no auth on Traefik dashboard).

## Adding a New Service

1. Create `services/my-app/` with a `Dockerfile`.
2. Add to `docker-compose.yml`:
   ```yaml
   my-app:
     build: ./services/my-app
     container_name: my-app
     labels:
       - "traefik.enable=true"
       - "traefik.http.services.my-app.loadbalancer.server.port=80"
     networks:
       - public-web
   ```
3. Add the host rule in `docker-compose.prod.yml` and `docker-compose.override.yml`.
4. If it needs a database, add the `CREATE DATABASE` to `scripts/init-databases.sql`.
5. Push to `main` — CI/CD deploys automatically.

## CI/CD

Pushes to `main` trigger a GitHub Actions workflow that SSHs into the VPS, pulls the latest code, refreshes registry images, and recreates the containers.

Required GitHub secrets:
- `VPS_HOST`
- `VPS_USER`
- `VPS_PASSWORD`

The deploy script runs:
```bash
git pull origin main
docker compose ... pull        # refreshes dogeclaw + other registry images
docker compose ... down --remove-orphans
docker compose ... up -d --build   # builds local services (admin, default, ollama)
```

DogeClaw upgrades happen by bumping the image tag in `docker-compose.yml` (e.g. `:1.0` → `:1.1`) and pushing — the `pull` step grabs the new image. Rolling within the same major.minor (`1.0.x` patches) needs no NullSpace push at all; the next deploy here picks them up via `pull`.

Ollama is not redeployed automatically — start it manually on the VPS when needed.

Mockingbird (`ghcr.io/ashrafbeshtawi/mocking-bird:latest`), like telebot, portfolio and datenflow, is pulled from GHCR and carries the `com.centurylinklabs.watchtower.enable=true` label — watchtower picks up new upstream images within about a minute, no NullSpace push needed.

## Backups

Two-layer strategy: nightly local dumps + encrypted off-site copies to Backblaze B2.

### What gets backed up

- **PostgreSQL** — every database (`nullspace`, `glitchtip`, `dogeclaw`, …) via `pg_dumpall`
- **`/opt/NullSpace/.env`** — host-only secrets not in the repo
- **Named volumes**: `agent_workspace`, `uptime_kuma_data`, `letsencrypt`

Explicitly **not** backed up — recoverable by other means:
- `postgres_data` (covered by the pg dump above)
- `ollama_data` (re-pull models via `ollama pull`)
- `redis_data` (cache)
- `portainer_data` (reconfigure in minutes)
- `traefik_logs`, `goaccess_data`, `traffic_report` (traffic stats; losing them only resets the history)
- `garage_meta`, `garage_data` (object storage for files the apps keep for a limited time; lifecycle rules delete them anyway)
- Source code / container images (already on GitHub / GHCR)

### Layer 1 — local dumps

`bin/backup-postgres.sh` runs `pg_dumpall` against the running postgres container and writes `/var/backups/nullspace/pg-YYYY-MM-DD.sql.gz`. Retention: 14 days local (`find -mtime +14 -delete`).

### Layer 2 — off-site to Backblaze B2 (via restic)

`bin/backup-offsite.sh` calls the local script, tars the named volumes into a staging dir, and pushes everything to a [restic](https://restic.net/) repository on B2:

- **Client-side encryption** with a key you control (`RESTIC_PASSWORD`). B2 only ever sees opaque ciphertext.
- **Block-level deduplication** — day-2+ uploads are deltas, not full re-uploads.
- **Snapshot retention** via `restic forget --keep-daily 14 --keep-weekly 4 --keep-monthly 6 --prune`.

Credentials live in `/etc/nullspace-backup.env` (root, mode 600), separate from the project `.env` so they never leak into container env:

```
B2_ACCOUNT_ID=<keyID>
B2_ACCOUNT_KEY=<applicationKey>
RESTIC_REPOSITORY=b2:<bucket>
RESTIC_PASSWORD=<encryption key — store in password manager>
BACKUP_HEARTBEAT_URL=<optional Uptime Kuma push URL>
```

> ⚠ Lose `RESTIC_PASSWORD` and the backups are permanently unreadable — B2 cannot help. Keep a copy in a password manager off the VPS.

### One-time setup on a fresh VPS

```bash
apt install -y restic
sudo tee /etc/nullspace-backup.env >/dev/null <<EOF
B2_ACCOUNT_ID="..."
B2_ACCOUNT_KEY="..."
RESTIC_REPOSITORY="b2:<bucket>"
RESTIC_PASSWORD="<long-random>"
EOF
sudo chmod 600 /etc/nullspace-backup.env

set -a; . /etc/nullspace-backup.env; set +a
restic init

# Schedule the daily run as root
sudo crontab -e
# add: 0 3 * * * /opt/NullSpace/bin/backup-offsite.sh >> /var/log/nullspace-backup.log 2>&1
```

### Restoring

`bin/restore-offsite.sh` covers the common paths:

```bash
restore-offsite.sh list                # list snapshots
restore-offsite.sh check               # verify repo integrity
restore-offsite.sh env  <snap>         # restore .env only
restore-offsite.sh pg   <snap>         # replay latest pg dump from snapshot
restore-offsite.sh full <snap>         # stop stack → restore everything → bring back up
```

`<snap>` is a restic snapshot id or the literal `latest`. Destructive commands prompt before proceeding; set `NULLSPACE_RESTORE_YES=1` to skip prompts for unattended use.

`pg` and `full` both go through `bin/restore-postgres.sh`, which **replaces** the cluster rather than merging into it: it checks the dump (gzip + end marker) and that `postgres` really runs on `${COMPOSE_PROJECT_NAME}_postgres_data` before touching anything, stops the apps, drops and recreates the volume (aborting if it is still there afterwards or the new cluster has any role besides the superuser), and replays the dump with `ON_ERROR_STOP=1` under `pipefail`. Any SQL error ends the restore with a non-zero exit and leaves the apps stopped, so a half-restored database is never put back into use.

### Operational hygiene

- **Quarterly restore drill** — restore `latest` to a scratch directory and `gunzip -t` the dump. A backup you've never restored is hope, not insurance.
- **Dry run of the replay** — the drill above only proves the file is readable. To prove it replays cleanly without touching prod, load it into a throwaway container on any machine with Docker:
  ```bash
  docker run -d --name pg-drill -e POSTGRES_USER=nullspace -e POSTGRES_PASSWORD=drill -e POSTGRES_DB=postgres postgres:16-alpine
  sleep 10
  gunzip -c pg-YYYY-MM-DD.sql.gz | grep -vxF 'CREATE ROLE nullspace;' \
    | docker exec -i pg-drill psql -v ON_ERROR_STOP=1 -q -U nullspace -d postgres
  docker exec pg-drill psql -U nullspace -d postgres -c '\l'   # every app database is there
  docker rm -f pg-drill
  ```
  Use your `POSTGRES_USER` in place of `nullspace`. Exit code 0 and the expected databases mean the dump restores.
- **Heartbeat monitoring** — point an Uptime Kuma "Push" monitor at the `BACKUP_HEARTBEAT_URL`. If the daily run fails or the VPS is down, you find out within the hour instead of months later.
- **Log rotation** — `/etc/logrotate.d/nullspace` rotates `/var/log/nullspace-*.log` weekly.

## Repo Layout

```
NullSpace/
├── docker-compose.yml              # Base compose (all services)
├── docker-compose.prod.yml         # Prod overrides (HTTPS, basic auth, real domains)
├── docker-compose.override.yml     # Dev overrides (HTTP, localhost domains, mailpit)
├── .env / .env.example             # Secrets and config
├── bin/                            # VPS maintenance scripts (cron + admin panel buttons)
│   ├── deploy.sh                   # git pull + docker compose pull + up -d
│   ├── backup-postgres.sh          # daily pg_dumpall → /var/backups/nullspace
│   ├── backup-offsite.sh           # daily push to restic repo on B2
│   ├── restore-postgres.sh         # replay a local pg dump
│   ├── restore-offsite.sh          # list / check / restore from the B2 repo
│   ├── cleanup.sh                  # docker image + builder prune
│   ├── clear-access-log.sh         # daily: clear Traefik's access log (full IPs)
│   ├── renew-certs.sh              # nudge traefik to retry Let's Encrypt
│   ├── shell.sh                    # docker compose exec wrapper
│   └── fix-docker-api.sh           # one-shot Docker 26+ min-API-version workaround
├── scripts/
│   ├── cluster-init.sql            # Idempotent CREATE DATABASE statements run by postgres-init
│   └── garage-buckets.json         # Buckets, keys, quotas and lifecycle rules applied by garage-init
└── services/
    ├── admin/                      # PHP dashboard + ops buttons (deploy / backup / .env editor / etc.)
    ├── garage/                     # Garage config (single node, secrets from .env)
    ├── garage-init/                # Applies garage-buckets.json through Garage's admin API
    └── ollama/                     # Ollama LLM container (manual start)
```

DogeClaw lives in its own repo — see [github.com/ashrafbeshtawi/dogeclaw](https://github.com/ashrafbeshtawi/dogeclaw).
