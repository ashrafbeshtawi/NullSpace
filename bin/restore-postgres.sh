#!/bin/bash
# restore-postgres.sh — restore a pg_dumpall backup produced by backup-postgres.sh.
#
# Usage: ./bin/restore-postgres.sh /var/backups/nullspace/pg-2026-05-26.sql.gz
#
# DESTRUCTIVE: replaces the whole cluster with the dump. The dump has no DROP
# statements, so replaying it on top of live data would keep today's rows and
# fail on every existing object. Instead the postgres_data volume is dropped
# and recreated empty, then the dump is replayed into the fresh cluster.
#
# Requires a typed confirmation (NULLSPACE_RESTORE_YES=1 skips it —
# restore-offsite.sh has already asked). Stops every other service first so
# nothing holds a connection or races writes against the replay, then
# restarts them after. Any SQL error stops the replay and the script exits
# non-zero with the services left stopped, so a half-restored database is
# never put back into use.

set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "usage: $0 <path-to-pg-dump.sql.gz>" >&2
  exit 1
fi

DUMP="$1"

if [ ! -f "$DUMP" ]; then
  echo "error: $DUMP not found" >&2
  exit 1
fi
# Absolute, so a relative path still points at the same file after the cd below.
DUMP=$(realpath -- "$DUMP")

PROJECT_DIR="${NULLSPACE_PROJECT_DIR:-/opt/NullSpace}"
cd "$PROJECT_DIR"

set +u -a
. ./.env
set -u +a

COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-nullspace}"
PG_VOLUME="${COMPOSE_PROJECT_NAME}_postgres_data"
compose=(docker compose -f docker-compose.yml -f docker-compose.prod.yml)

# Check the dump before anything is dropped: a corrupt or truncated file
# must not cost the current cluster.
echo "==> checking $DUMP"
gzip -t "$DUMP"
if [[ "$(gzip -dc "$DUMP" | tail -n 20)" != *"PostgreSQL database cluster dump complete"* ]]; then
  echo "error: $DUMP is incomplete (no end marker), nothing was changed" >&2
  exit 1
fi

# Make sure PG_VOLUME really is the volume postgres runs on before anything
# is stopped or dropped. With a wrong name (COMPOSE_PROJECT_NAME not matching
# the real project) the rm below would remove nothing, the old cluster would
# come back up and the DROP DATABASE would hit live data. No postgres
# container at all is fine: a fresh host during disaster recovery.
if docker inspect postgres >/dev/null 2>&1; then
  MOUNTED=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' postgres)
  if [ "$MOUNTED" != "$PG_VOLUME" ]; then
    echo "error: the postgres container runs on volume '${MOUNTED:-<none>}', expected '$PG_VOLUME' (check COMPOSE_PROJECT_NAME), nothing was changed" >&2
    exit 1
  fi
fi

if [ "${NULLSPACE_RESTORE_YES:-}" != "1" ]; then
  echo "About to DROP the postgres_data volume and restore $DUMP into a fresh cluster."
  echo "All current data in every database will be lost. Type 'yes' to continue:"
  read -r CONFIRM
  if [ "$CONFIRM" != "yes" ]; then
    echo "aborted."
    exit 1
  fi
fi

# Every running service except postgres, traefik and admin. postgres stays
# up only until it is removed with its volume below. admin must keep
# running: this script may be running inside it (admin panel), and it only
# reaches docker through the socket, it does not mount postgres_data.
# Derived at runtime so a new database consumer never has to be added here
# by hand; a hardcoded list drifted out of sync with cluster-init.sql.
# The ps runs on its own line so a compose failure aborts here (set -e)
# instead of looking like "nothing running"; grep only exits 1 for no match.
RUNNING=$("${compose[@]}" ps --services --status running)
APPS=$(grep -vxE 'postgres|traefik|admin' <<<"$RUNNING" || true)

# From the first stop on, every way out except the end of the script
# (failed command, exit, a stop that fails halfway) reports the failure.
DONE=0
trap '[ "$DONE" = 1 ] || echo "error: restore FAILED — services left stopped: $(echo $APPS). Fix the cause and rerun." >&2' EXIT

echo "==> stopping services: $(echo $APPS)"
if [ -n "$APPS" ]; then
  "${compose[@]}" stop $APPS
fi

echo "==> recreating $PG_VOLUME"
# Only the postgres service mounts the volume. Nothing else is removed: if
# another container still references it, volume rm fails and the restore
# stops here, rather than force-removing a container that may be running
# this script.
"${compose[@]}" rm -sf postgres
if docker volume inspect "$PG_VOLUME" >/dev/null 2>&1; then
  docker volume rm "$PG_VOLUME" >/dev/null
fi
"${compose[@]}" up -d --no-deps postgres

# Over TCP on purpose: during first init the entrypoint runs a temporary
# server on the unix socket only, which would look ready too early.
echo "==> waiting for the fresh cluster"
READY=0
for _ in $(seq 1 60); do
  if "${compose[@]}" exec -T postgres pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 1
done
if [ "$READY" != "1" ]; then
  echo "error: postgres did not come up within 60s" >&2
  exit 1
fi

# Last guard before the DROP: an initdb-fresh cluster has no roles besides
# the superuser. Anything else means the old data is still there.
EXTRA_ROLES=$("${compose[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -tA -U "$POSTGRES_USER" -d postgres \
  -c "SELECT count(*) FROM pg_roles WHERE rolname !~ '^pg_' AND rolname <> current_user")
if [ "$EXTRA_ROLES" != "0" ]; then
  echo "error: the cluster is not fresh ($EXTRA_ROLES roles besides $POSTGRES_USER), refusing to drop $POSTGRES_DB" >&2
  exit 1
fi

# The fresh cluster already has the superuser role and POSTGRES_DB from
# initdb. Drop that database so the dump recreates it with its own owner and
# settings, and skip the dump's CREATE ROLE for the superuser — the only two
# statements that would otherwise fail on an empty cluster.
if [ -n "${POSTGRES_DB:-}" ] && [ "$POSTGRES_DB" != "postgres" ]; then
  "${compose[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres \
    -c "DROP DATABASE IF EXISTS \"$POSTGRES_DB\""
fi

echo "==> replaying dump"
gunzip -c "$DUMP" \
  | grep -vxF -e "CREATE ROLE $POSTGRES_USER;" -e "CREATE ROLE \"$POSTGRES_USER\";" \
  | "${compose[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -q -U "$POSTGRES_USER" -d postgres

# A dump taken before per-app roles existed recreates every object owned by
# the superuser, which the apps (now logging in as their own roles) can't
# use. cluster-init.sql re-creates the roles, re-syncs their passwords from
# .env and hands each app's objects back to its role. Through the prod
# compose like every other call here, so its ${<APP>_DB_PASSWORD:?} guard
# applies and a missing password can never re-sync a role to empty.
echo "==> re-applying cluster roles + ownership (postgres-init)"
"${compose[@]}" run --rm --no-deps postgres-init

echo "==> restarting services"
if [ -n "$APPS" ]; then
  "${compose[@]}" start $APPS
fi
DONE=1

echo "==> done."
