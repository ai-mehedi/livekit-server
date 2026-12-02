#!/usr/bin/env bash
# New LiveKit API key + secret (e.g. after a leak). Live rooms are dropped and rejoin with new
# tokens once the backend has the new values, so paste them into Admin -> Settings -> Live video
# right away (or switch the media provider to Agora first and back afterwards).
set -euo pipefail
cd "$(dirname "$0")/.."
key="API$(openssl rand -hex 6)"
secret="$(openssl rand -hex 32)"
sed -i -e "s|^LIVEKIT_API_KEY=.*|LIVEKIT_API_KEY=$key|" -e "s|^LIVEKIT_API_SECRET=.*|LIVEKIT_API_SECRET=$secret|" .env
docker compose up -d livekit
cat <<EOF
New credentials (Admin -> Settings -> Live video):
  API key     $key
  API secret  $secret
EOF
