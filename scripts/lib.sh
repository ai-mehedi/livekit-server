#!/usr/bin/env bash
# Shared helpers: load .env and sign LiveKit JWTs (HS256) with openssl, no extra tools needed.
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[ -f .env ] || { echo "No .env: run install.sh first." >&2; exit 1; }
set -a; . ./.env; set +a

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# jwt '<json claims>' -> signed token
jwt() {
  local h p s
  h=$(printf '%s' '{"alg":"HS256","typ":"JWT"}' | b64url)
  p=$(printf '%s' "$1" | b64url)
  s=$(printf '%s' "$h.$p" | openssl dgst -sha256 -hmac "$LIVEKIT_API_SECRET" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}

# Server API call: api <Method> '<json body>'  (RoomService over Twirp, through the public URL)
api() {
  local now token
  now=$(date +%s)
  token=$(jwt "{\"iss\":\"$LIVEKIT_API_KEY\",\"nbf\":$((now - 10)),\"exp\":$((now + 60)),\"video\":{\"roomList\":true,\"roomAdmin\":true,\"roomCreate\":true}}")
  curl -fsS --max-time 10 -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d "$2" "https://$LIVEKIT_DOMAIN/twirp/livekit.RoomService/$1"
}
