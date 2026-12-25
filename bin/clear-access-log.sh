#!/bin/bash
# clear-access-log.sh — remove visitors' full IP addresses from Traefik's raw
# access log (GDPR: IP addresses are personal data).
#
# Traefik writes every request, with the client's full IP, to
# /var/log/traefik/access.log in the traefik_logs volume and never rotates or
# clears it. GoAccess has already stored its stats (with anonymized IPs) in
# goaccess_data, so the raw log is not needed once GoAccess has read it.
#
# Order matters (tested, see #76):
#   1. Stop GoAccess. If the log is cleared while it runs, it silently stops
#      counting until it is restarted. Stopping it also saves its stats.
#   2. Truncate the log. Traefik keeps writing to the same file from the
#      start, no restart needed.
#   3. Start GoAccess again. It counts new requests normally; only requests in
#      the second or two while it was stopped are not counted.
#
# If GoAccess cannot be stopped, the log is left as is (clearing it would
# break the dashboard) and the script exits non-zero. GoAccess is started
# again only if it was running before. If Traefik is not running, the log is
# cleared through the volume instead.
#
# Intended as a daily cron job in root's crontab on the VPS:
#   0 4 * * * /opt/NullSpace/bin/clear-access-log.sh >> /var/log/nullspace-access-log.log 2>&1

set -uo pipefail

COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-nullspace}"
LOG_DIR=/var/log/traefik
LOG_FILE=access.log

running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]
}

echo "==> $(date -Iseconds) — clearing $LOG_DIR/$LOG_FILE"

GOACCESS_WAS_RUNNING=false
if running goaccess; then
    GOACCESS_WAS_RUNNING=true
    echo "==> stopping goaccess"
    if ! docker stop goaccess >/dev/null; then
        echo "error: could not stop goaccess, log left as is" >&2
        exit 1
    fi
fi

STATUS=0
if running traefik; then
    docker exec traefik truncate -s 0 "$LOG_DIR/$LOG_FILE" || STATUS=1
else
    VOLUME="${COMPOSE_PROJECT_NAME}_traefik_logs"
    echo "==> traefik is not running, clearing the log through volume $VOLUME"
    if docker volume inspect "$VOLUME" >/dev/null 2>&1; then
        docker run --rm -v "$VOLUME":/logs busybox \
            sh -c "[ ! -e /logs/$LOG_FILE ] || truncate -s 0 /logs/$LOG_FILE" || STATUS=1
    else
        echo "    volume $VOLUME not present on this host, nothing to clear"
    fi
fi
if [ "$STATUS" -ne 0 ]; then
    echo "error: clearing the log failed" >&2
fi

if [ "$GOACCESS_WAS_RUNNING" = true ]; then
    echo "==> starting goaccess"
    if ! docker start goaccess >/dev/null; then
        echo "error: could not start goaccess again, the traffic dashboard stops updating" >&2
        STATUS=1
    fi
fi

[ "$STATUS" -eq 0 ] && echo "==> $(date -Iseconds) — done"
exit "$STATUS"
