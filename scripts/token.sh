#!/usr/bin/env bash
# Make a test join token and links to try the server from a browser or phone.
#   ./scripts/token.sh [room] [identity] [hours]
set -euo pipefail
. "$(dirname "$0")/lib.sh"

room=${1:-test-room}
identity=${2:-tester-$RANDOM}
hours=${3:-2}
now=$(date +%s)

token=$(jwt "{\"iss\":\"$LIVEKIT_API_KEY\",\"sub\":\"$identity\",\"name\":\"$identity\",\"nbf\":$((now - 10)),\"exp\":$((now + hours * 3600)),\"video\":{\"room\":\"$room\",\"roomJoin\":true,\"canPublish\":true,\"canSubscribe\":true,\"canPublishData\":true}}")

cat <<EOF
Room:      $room
Identity:  $identity (valid ${hours}h)
URL:       wss://$LIVEKIT_DOMAIN
Token:     $token

Video call test (open on two devices, each with its own token):
  https://meet.livekit.io/custom?liveKitUrl=wss://$LIVEKIT_DOMAIN&token=$token

Connection test (UDP, TCP, TURN):
  https://livekit.io/connection-test  -> URL wss://$LIVEKIT_DOMAIN, token above
EOF
