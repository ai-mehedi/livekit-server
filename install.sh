#!/usr/bin/env bash
# Momoin LiveKit server: one-shot install on a fresh Ubuntu VPS (tested target: OVH VPS-4, Ubuntu 26.04).
# Safe to run again: it keeps .env values, certificates and data, and only re-applies config.
#
#   scp -r livekit-project root@VPS:/opt/livekit
#   ssh root@VPS 'cd /opt/livekit && ./install.sh'
set -euo pipefail
cd "$(dirname "$0")"
DIR=$(pwd)

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!!  %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mxx  %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "install.sh failed at line $LINENO: $BASH_COMMAND"' ERR

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo ./install.sh)."
. /etc/os-release
[ "${ID:-}" = ubuntu ] || warn "Built for Ubuntu; this is ${PRETTY_NAME:-unknown}. Continuing."
chmod 700 "$DIR"

# --- 1. Packages ----------------------------------------------------------------------------------
say "Updating the system and installing base packages"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
apt-get update -qq
apt-get -y -qq -o Dpkg::Options::=--force-confold upgrade
apt-get install -y -qq ca-certificates curl gnupg openssl gettext-base jq dnsutils \
  ufw fail2ban unattended-upgrades chrony htop iftop
apt-get install -y -qq python3-systemd >/dev/null 2>&1 || true   # fail2ban systemd backend

# Accurate time: room tokens carry nbf/exp, so a drifting clock rejects joins.
systemctl enable --now chrony >/dev/null 2>&1 || true
# Security updates install themselves (no automatic reboot).
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# --- 2. Docker ------------------------------------------------------------------------------------
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  say "Installing Docker"
  if ! curl -fsSL https://get.docker.com | sh; then
    warn "Docker's repository has no packages for this Ubuntu yet; using Ubuntu's own."
    apt-get install -y -qq docker.io docker-compose-v2
  fi
fi
mkdir -p /etc/docker
if [ ! -f /etc/docker/daemon.json ]; then
  cat >/etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "50m", "max-file": "5" },
  "live-restore": true
}
EOF
  systemctl restart docker
fi
systemctl enable --now docker >/dev/null
docker compose version

# --- 3. Kernel tuning -----------------------------------------------------------------------------
say "Tuning the kernel for WebRTC (UDP buffers, BBR, file limits)"
modprobe tcp_bbr 2>/dev/null || true
echo tcp_bbr >/etc/modules-load.d/bbr.conf
install -m 644 system/99-livekit.conf /etc/sysctl.d/99-livekit.conf
sysctl -q --system
mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nDefaultLimitNOFILE=1048576\n' >/etc/systemd/system.conf.d/limits.conf

# --- 4. Settings (.env) ---------------------------------------------------------------------------
say "Preparing .env"
[ -f .env ] || cp .env.example .env
chmod 600 .env

setenv() {  # setenv KEY VALUE: set only when empty in .env
  local cur
  cur=$(grep -E "^$1=" .env | head -1 | cut -d= -f2- || true)
  if [ -z "$cur" ]; then
    if grep -qE "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >>.env; fi
  fi
}
rand() { openssl rand -hex "$1"; }   # $1 bytes -> 2*$1 hex chars

DETECTED_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
SEEN_IP=$(curl -4 -fsS --max-time 5 https://api.ipify.org || true)
if [ -n "$SEEN_IP" ] && [ "$DETECTED_IP" != "$SEEN_IP" ]; then
  die "Interface IP $DETECTED_IP differs from the public IP $SEEN_IP (NAT). Set PUBLIC_IP in .env and set rtc.use_external_ip: true in templates/livekit.yaml."
fi
setenv PUBLIC_IP "$DETECTED_IP"
setenv LIVEKIT_API_KEY "API$(rand 6)"
setenv LIVEKIT_API_SECRET "$(rand 32)"
setenv REDIS_PASSWORD "$(rand 24)"
setenv GRAFANA_ADMIN_PASSWORD "$(rand 12)"

set -a; . ./.env; set +a
[ -n "${ACME_EMAIL:-}" ] || die "Set ACME_EMAIL in $DIR/.env (Let's Encrypt account), then run ./install.sh again."
[ -n "${LIVEKIT_DOMAIN:-}" ] && [ -n "${TURN_DOMAIN:-}" ] || die "Set LIVEKIT_DOMAIN and TURN_DOMAIN in .env."

# --- 5. DNS ---------------------------------------------------------------------------------------
say "Checking DNS"
DNS_OK=1
for d in "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do
  got=$(dig +short A "$d" @1.1.1.1 | tail -1)
  if [ "$got" = "$PUBLIC_IP" ]; then
    echo "  $d -> $got  OK"
  else
    DNS_OK=0
    warn "$d resolves to '${got:-nothing}', not $PUBLIC_IP. Point an A record at $PUBLIC_IP with the Cloudflare proxy OFF (DNS only)."
  fi
done

# --- 6. Firewall ----------------------------------------------------------------------------------
say "Configuring the firewall (ufw)"
# Ubuntu 24.04+ starts sshd on demand (ssh.socket), so /run/sshd may not exist and `sshd -T` fails.
mkdir -p /run/sshd
SSH_PORT=$( { sshd -T 2>/dev/null || true; } | awk '/^port /{print $2; exit}')
[ -n "$SSH_PORT" ] || SSH_PORT=$( { grep -hsE '^\s*Port\s+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf || true; } | awk '{print $2; exit}')
SSH_PORT=${SSH_PORT:-22}
echo "  SSH port: $SSH_PORT"
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw limit "$SSH_PORT"/tcp comment 'SSH (rate limited)' >/dev/null
ufw allow 80/tcp comment 'ACME HTTP challenge / redirect' >/dev/null
ufw allow 443/tcp comment 'LiveKit wss + TURN/TLS' >/dev/null
ufw allow 443/udp comment 'TURN/UDP' >/dev/null
ufw allow 7881/tcp comment 'WebRTC ICE/TCP' >/dev/null
ufw allow 50000:60000/udp comment 'WebRTC media' >/dev/null
ufw --force enable >/dev/null
ufw status verbose | sed 's/^/  /'

# --- 7. SSH protection ----------------------------------------------------------------------------
say "fail2ban for SSH"
install -m 644 system/jail.local /etc/fail2ban/jail.d/momoin.local
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban || warn "fail2ban did not start; check: journalctl -u fail2ban"

if [ "${HARDEN_SSH:-0}" = 1 ]; then
  if find /root/.ssh /home/*/.ssh -name authorized_keys -size +0 2>/dev/null | grep -q .; then
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\n' \
      >/etc/ssh/sshd_config.d/60-momoin.conf
    sshd -t || die "sshd config test failed; check /etc/ssh/sshd_config.d/60-momoin.conf"
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
    echo "  SSH: keys only."
  else
    warn "HARDEN_SSH=1 but no SSH key is installed; password login left on (you would be locked out)."
  fi
fi

# --- 8. Config + service --------------------------------------------------------------------------
say "Rendering configuration"
./scripts/render.sh

PROFILES=""
[ "${MONITORING:-0}" = 1 ] && PROFILES="--profile monitoring"
sed -e "s|__DIR__|$DIR|" -e "s|__PROFILES__|$PROFILES|" system/livekit-docker.service \
  >/etc/systemd/system/livekit-docker.service
systemctl daemon-reload
systemctl enable livekit-docker >/dev/null

say "Pulling images and starting LiveKit"
docker compose $PROFILES pull -q
docker compose $PROFILES up -d --remove-orphans
sleep 8
docker compose $PROFILES ps

# --- 9. Summary -----------------------------------------------------------------------------------
say "Done"
cat <<EOF

  LiveKit URL     wss://$LIVEKIT_DOMAIN
  API key         $LIVEKIT_API_KEY
  API secret      (in $DIR/.env: LIVEKIT_API_SECRET)

  Backend: Admin -> Settings -> Live video
    LiveKit URL      wss://$LIVEKIT_DOMAIN
    API key / secret the two values above
    Media provider   LiveKit  (Agora stays configured: switch back there at any time)

  Check everything:  $DIR/scripts/check.sh
  Logs:              cd $DIR && docker compose logs -f livekit caddy
EOF
[ "$DNS_OK" = 1 ] || warn "DNS is not pointing here yet: certificates will be issued automatically once it does (Caddy retries)."
if [ -n "$PROFILES" ]; then echo "  Grafana:  ssh -L 3000:127.0.0.1:3000 root@$PUBLIC_IP  then http://localhost:3000 (admin / GRAFANA_ADMIN_PASSWORD in .env)"; fi
