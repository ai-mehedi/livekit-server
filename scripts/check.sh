#!/usr/bin/env bash
# Health check for the LiveKit server. Run on the VPS: ./scripts/check.sh
set -uo pipefail
. "$(dirname "$0")/lib.sh"

ok=0; bad=0
pass() { printf '  \033[32mOK\033[0m   %s\n' "$*"; ok=$((ok + 1)); }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; bad=$((bad + 1)); }
section() { printf '\n\033[1m%s\033[0m\n' "$*"; }

section "Containers"
for s in livekit caddy redis; do
  st=$(docker compose ps --format '{{.Service}} {{.State}}' 2>/dev/null | awk -v s="$s" '$1==s{print $2}')
  [ "$st" = running ] && pass "$s running" || fail "$s is '${st:-missing}' (docker compose logs $s)"
done

section "DNS (must be DNS only, no Cloudflare proxy)"
DOMAINS=("$LIVEKIT_DOMAIN" "$TURN_DOMAIN")
[ "${MONITORING:-0}" = 1 ] && DOMAINS+=("${GRAFANA_DOMAIN:-}")
for d in "${DOMAINS[@]}"; do
  got=$(dig +short A "$d" @1.1.1.1 | tail -1)
  [ "$got" = "$PUBLIC_IP" ] && pass "$d -> $got" || fail "$d -> '${got:-nothing}', expected $PUBLIC_IP"
done

section "Ports listening"
ss -lntu | awk '{print $1, $5}' >/tmp/.lk-ports
chk() { grep -qE "^$1 .*:$2\$" /tmp/.lk-ports && pass "$3 ($1 $2)" || fail "$3 ($1 $2) not listening"; }
chk tcp 443  "Caddy: wss + TURN/TLS"
chk tcp 80   "Caddy: ACME / redirect"
chk tcp 7880 "LiveKit signalling (local)"
chk tcp 7881 "LiveKit ICE/TCP"
chk tcp 5349 "LiveKit TURN behind Caddy (local)"
chk udp 443  "LiveKit TURN/UDP"
chk tcp 6379 "Redis (local)"
rm -f /tmp/.lk-ports

section "TLS certificates"
for d in "${DOMAINS[@]}"; do
  end=$(echo | timeout 8 openssl s_client -connect "$PUBLIC_IP:443" -servername "$d" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
  if [ -n "$end" ]; then
    days=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
    [ "$days" -gt 7 ] && pass "$d valid, $days days left (auto renews)" || fail "$d expires in $days days"
  else
    fail "$d: no certificate yet (docker compose logs caddy | grep -i obtain)"
  fi
done

section "LiveKit"
body=$(curl -fsS --max-time 8 "https://$LIVEKIT_DOMAIN/" 2>/dev/null)
[ "$body" = OK ] && pass "https://$LIVEKIT_DOMAIN answers OK" || fail "https://$LIVEKIT_DOMAIN answered '${body:-nothing}'"
if rooms=$(api ListRooms '{}' 2>/dev/null); then
  pass "server API + API key work ($(echo "$rooms" | jq '.rooms | length') rooms open now)"
else
  fail "server API call failed: API key/secret mismatch or LiveKit down"
fi
errs=$(docker compose logs --since 30m livekit 2>/dev/null | grep -c '"level":"error"')
[ "$errs" -eq 0 ] && pass "no errors in the last 30 min of logs" || fail "$errs error lines in the last 30 min (docker compose logs --since 30m livekit | grep error)"

if [ "${MONITORING:-0}" = 1 ]; then
  section "Monitoring"
  for s in prometheus node-exporter grafana; do
    st=$(docker compose --profile monitoring ps --format '{{.Service}} {{.State}}' 2>/dev/null | awk -v s="$s" '$1==s{print $2}')
    [ "$st" = running ] && pass "$s running" || fail "$s is '${st:-missing}' (./scripts/update.sh)"
  done
  if up=$(curl -fsS --max-time 5 'http://127.0.0.1:9090/api/v1/query?query=up' 2>/dev/null); then
    down=$(echo "$up" | jq -r '.data.result[] | select(.value[1]=="0") | .metric.job' | tr '\n' ' ')
    [ -z "$down" ] && pass "Prometheus scrapes livekit, node, caddy" || fail "Prometheus can't scrape: $down"
  else
    fail "Prometheus not answering on 127.0.0.1:9090"
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "https://${GRAFANA_DOMAIN:-}/login")
  [ "$code" = 200 ] && pass "Grafana login page https://$GRAFANA_DOMAIN" || fail "https://$GRAFANA_DOMAIN/login answered $code"
fi

section "Host"
rmem=$(sysctl -n net.core.rmem_max)
[ "$rmem" -ge 16777216 ] && pass "UDP buffers $rmem" || fail "UDP buffers only $rmem (sysctl --system)"
[ "$(sysctl -n net.ipv4.tcp_congestion_control)" = bbr ] && pass "TCP BBR" || fail "TCP congestion control is not BBR"
ufw status | grep -q 'Status: active' && pass "firewall active" || fail "firewall inactive"
timedatectl show -p NTPSynchronized --value | grep -q yes && pass "clock synced" || fail "clock not synced (chronyc tracking)"
read -r load _ </proc/loadavg; pass "load $load on $(nproc) vCPU, $(free -h | awk '/Mem/{print $3"/"$2}') RAM used, disk $(df -h / | awk 'NR==2{print $5}') used"

printf '\n%d OK, %d failed\n' "$ok" "$bad"
[ "$bad" -eq 0 ] && echo "Phone test: ./scripts/token.sh, then open the printed meet.livekit.io link."
exit $((bad > 0))
