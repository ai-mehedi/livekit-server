#!/usr/bin/env bash
# Render templates/*.yaml|conf -> config/ using the values in .env. Only the listed variables are
# substituted, so other "$" text in the templates is left alone.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || { echo "No .env: run install.sh first." >&2; exit 1; }
set -a; . ./.env; set +a

for v in LIVEKIT_DOMAIN TURN_DOMAIN ACME_EMAIL PUBLIC_IP REDIS_PASSWORD; do
  [ -n "${!v:-}" ] || { echo "$v is empty in .env" >&2; exit 1; }
done

VARS='${LIVEKIT_DOMAIN} ${TURN_DOMAIN} ${ACME_EMAIL} ${PUBLIC_IP} ${REDIS_PASSWORD}'
mkdir -p config data/caddy data/redis
umask 077
for f in livekit.yaml caddy.yaml redis.conf; do
  envsubst "$VARS" < "templates/$f" > "config/$f.tmp"
  mv "config/$f.tmp" "config/$f"
done
# Containers read these as their own users (redis = uid 999).
chmod 644 config/*
echo "Rendered config/ for $LIVEKIT_DOMAIN / $TURN_DOMAIN on $PUBLIC_IP"
