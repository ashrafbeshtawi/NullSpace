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

# Every running service except postgres itself, traefik, and admin (this
# script may be running from the admin panel — stopping admin would kill
# it). Derived at runtime so a new database consumer never has to be added
# here by hand; a hardcoded list drifted out of sync with cluster-init.sql.
APPS=$("${compose[@]}" ps --services --status running | grep -vxE 'postgres|traefik|admin' || true)

echo "==> stopping services: $(echo $APPS)"
if [ -n "$APPS" ]; then
  "${compose[@]}" stop $APPS
fi

trap 'echo "error: restore FAILED — services left stopped: $(echo $APPS). Fix the cause and rerun." >&2' ERR

echo "==> recreating $PG_VOLUME"
# A volume can't be removed while a container (even a stopped one, like the
# one-shot postgres-init) still references it.
USERS=$(docker ps -aq --filter "volume=$PG_VOLUME")
if [ -n "$USERS" ]; then
  docker rm -f $USERS >/dev/null
fi
if docker volume inspect "$PG_VOLUME" >/dev/null 2>&1; then
  docker volume rm "$PG_VOLUME" >/dev/null
fi
if docker volume inspect "$PG_VOLUME" >/dev/null 2>&1; then
  echo "error: $PG_VOLUME still exists after removal" >&2
  false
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
  false
fi

# Last guard before the DROP: an initdb-fresh cluster has no roles besides
# the superuser. Anything else means the old data is still there.
EXTRA_ROLES=$("${compose[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -tA -U "$POSTGRES_USER" -d postgres \
  -c "SELECT count(*) FROM pg_roles WHERE rolname !~ '^pg_' AND rolname <> current_user")
if [ "$EXTRA_ROLES" != "0" ]; then
  echo "error: the cluster is not fresh ($EXTRA_ROLES roles besides $POSTGRES_USER), refusing to drop $POSTGRES_DB" >&2
  false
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

trap - ERR

echo "==> restarting services"
if [ -n "$APPS" ]; then
  "${compose[@]}" start $APPS
fi

echo "==> done."
