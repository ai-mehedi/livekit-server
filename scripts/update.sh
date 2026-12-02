#!/usr/bin/env bash
# Apply template / version changes: re-render config, pull pinned images, restart what changed.
# Upgrading LiveKit: change the image tag in docker-compose.yml, then run this (rooms reconnect
# by themselves; do it at a quiet hour).
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . ./.env; set +a
PROFILES=""
[ "${MONITORING:-0}" = 1 ] && PROFILES="--profile monitoring"

./scripts/render.sh
docker compose $PROFILES pull -q
docker compose $PROFILES up -d --remove-orphans
# Config files are bind-mounted: recreate doesn't happen on content change, so restart to reload.
docker compose restart livekit caddy
docker image prune -f >/dev/null
docker compose $PROFILES ps
