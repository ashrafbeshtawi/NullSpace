#!/bin/bash
# deploy.sh — pull latest code + images and redeploy the prod stack.
#
# Runs from /opt/NullSpace on the VPS. Pulls newest commits, refreshes any
# remote images (e.g. ghcr.io/ashrafbeshtawi/datenflow:latest, dogeclaw, etc.),
# and recreates only the containers whose image or config actually changed.
# --remove-orphans cleans up services that were removed from compose files.
#
# The admin panel's Deploy button runs this script inside the admin container.
# `up -d` recreates admin when its image or config changed, and stopping admin
# kills every process in it: the deploy would stop halfway and leave the stack
# down. So inside a container the script starts itself again in a container of
# the admin image, which keeps running when admin goes away. The panel only
# streams that container's output, and `docker logs nullspace-deploy` keeps it
# until the next deploy.

set -e

if [ -f /.dockerenv ] && [ -z "${NULLSPACE_DEPLOY_RUNNER:-}" ]; then
    image=$(docker inspect --format '{{.Image}}' admin)
    # Removes the previous, finished deploy container. A running one stays, and
    # its name then makes `docker run` below fail: one deploy at a time.
    docker rm nullspace-deploy >/dev/null 2>&1 || true
    echo "==> deploying in container nullspace-deploy; if this output stops, admin was recreated: docker logs nullspace-deploy"
    # --sig-proxy=false: a signal to this process must not reach the deploy.
    exec docker run --name nullspace-deploy --sig-proxy=false \
        -e NULLSPACE_DEPLOY_RUNNER=1 \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v /opt/NullSpace:/opt/NullSpace \
        --entrypoint /opt/NullSpace/bin/deploy.sh \
        "$image"
fi

cd /opt/NullSpace

echo "==> git pull"
git pull --ff-only

echo "==> docker compose pull"
docker compose -f docker-compose.yml -f docker-compose.prod.yml pull

echo "==> docker compose up -d"
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --remove-orphans

echo "==> running containers"
docker compose -f docker-compose.yml -f docker-compose.prod.yml ps
