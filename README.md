# Momoin LiveKit server

Self-hosted LiveKit for Momoin's live rooms, PK, seats and voice rooms, on one OVH VPS-4
(8 vCore, 24 GB RAM, 3 Gbps unlimited, Singapore, Ubuntu 26.04). **Agora stays configured as the
backup**: Admin → Settings → Live video → *Media provider* switches between them at any time, and
each stream keeps the provider it started with (`streams.media_provider`), so a switch never splits a
live room.

## What runs

```
                 phone (app)                              Laravel backend
                     │  wss://livekit.momoin.app           │ server API (kick) over https
                     ▼                                     ▼
 TCP 443 ── Caddy (layer4, Let's Encrypt) ──┬── SNI livekit.* ─► LiveKit 127.0.0.1:7880 (signalling + API)
                                            └── SNI turn.*    ─► LiveKit TURN 127.0.0.1:5349 (TURN/TLS)
 UDP 50000-60000 ─► LiveKit media (direct, best path)
 TCP 7881        ─► LiveKit ICE/TCP (UDP blocked)
 UDP 443         ─► LiveKit TURN/UDP (strict firewalls / carrier NAT)
 Redis 127.0.0.1:6379 (room state, needed later for recording/egress)
 Grafana at https://monitor.momoin.app (via Caddy, login required); Prometheus + node-exporter on 127.0.0.1
```

| Piece | Version | Why |
|---|---|---|
| `livekit/livekit-server` | v1.13.11 (latest) | SFU + embedded TURN |
| `livekit/caddyl4` | v2.11.3 | TLS for signalling *and* TURN on the same port 443, auto-renewing certificates |
| `redis` | 7.4.12-alpine | LiveKit state; lets you add Egress (recording / RTMP to CDN) later without changes |
| Prometheus / Grafana / node-exporter | v3.16.0 / 13.2.6 / v1.12.1 | rooms, viewers, bandwidth, loss, RTT, CPU dashboard |

Connection order a phone tries: UDP direct → TCP 7881 → TURN/UDP 443 → TURN/TLS 443. A phone that can
open any HTTPS website can join.

### Tuning choices (templates/livekit.yaml)

- **Only the public IP is advertised** (`node_ip` + `ips.includes`): no Docker 172.x or IPv6
  link-local candidates that phones try first and time out on (the black-screen-on-join issue on the
  test server).
- **`allow_pause: false`**: on a bad network a viewer drops to the 360p/180p layer instead of the video
  freezing.
- **Faster keyframes** (`pli_throttle` 300/500/700 ms): new viewers see the picture sooner.
- **RED audio** to subscribers: audio survives packet loss.
- **`departure_timeout: 60`, `empty_timeout: 600`**: a host whose network drops can rejoin the same room.
- **`limit.bytes_per_sec`** at 2.4 Gbps: new joins are refused before the 3 Gbps port saturates,
  so people already watching stay smooth.
- Host: 16 MB UDP buffers, BBR, reserved port ranges, 1M file limit (`system/99-livekit.conf`).

### 720p

The app now publishes **720×1280 @ 24 fps, 1.7 Mbps** with simulcast layers 360p (500 kbps) and
180p (150 kbps) (`momoin-app/src/lib/live-media-livekit.ts`). A viewer full screen on a good network
gets 720p; weak networks automatically get the smaller layer. Needs a new app build.

### Capacity (rough)

Per viewer ≈ 1.8 Mbps at 720p. The 2.4 Gbps cap ≈ **1,300 viewers watching at the same time**; LiveKit's
default track limit on 8 vCPU (3,200 tracks) ≈ 1,500. Today's load (≈10 hosts × 15 viewers = 150) is about
10% of this server. Watch the Grafana *CPU busy* and *Bandwidth* panels; add a second node (Redis is
already in place) when either stays above ~60% at peak.

## Install

### 1. DNS (Cloudflare)

Both records point to the VPS IP and must be **DNS only (grey cloud)**. WebRTC and TURN can't pass through
the Cloudflare proxy, and Caddy needs direct access to get certificates.

| Type | Name | Value | Proxy |
|---|---|---|---|
| A | `livekit` | `139.99.107.152` | DNS only |
| A | `turn` | `139.99.107.152` | DNS only |

These names currently point at the old test server (169.58.122.49). Set the records' TTL to 1–5 min a day
before you switch.

### 2. Server

```sh
# from this Mac
scp -r livekit-project root@139.99.107.152:/opt/livekit

ssh root@139.99.107.152
cd /opt/livekit
cp .env.example .env && nano .env      # set ACME_EMAIL (domains are already filled)
./install.sh
```

`install.sh` updates Ubuntu, installs Docker, tunes the kernel, sets up the firewall (ufw), fail2ban,
automatic security updates and time sync, creates the API key/secret, renders the config, starts everything
under the `livekit-docker` systemd service (starts on boot), and prints the values for the admin panel.
You can run it again safely: it keeps `.env`, certificates and data.

OVH: leave the control panel's *Network firewall* off, or give it the same ports as ufw
(22, 80, 443/tcp, 443/udp, 7881/tcp, 50000-60000/udp).

### 3. Check

```sh
./scripts/check.sh      # containers, DNS, ports, certificates, API key, UDP buffers, firewall, clock
./scripts/token.sh      # test token + a meet.livekit.io link: open it on two phones for a video call
```

Also run <https://livekit.io/connection-test> with the token: UDP, TCP and TURN should all pass.

### 4. Backend

Admin → Settings → Live video:

| Field | Value |
|---|---|
| LiveKit URL | `wss://livekit.momoin.app` |
| LiveKit API URL | leave empty (uses the public https URL) |
| API key / API secret | printed by `install.sh` (also in `/opt/livekit/.env`) |
| Media provider | **LiveKit** when you're ready; **Agora** to fall back |

Live rooms already running keep their provider; new rooms use the new one.

## Operate

```sh
cd /opt/livekit
docker compose logs -f livekit           # live logs (JSON)
docker compose logs caddy | grep -i obtain   # certificate issuance
systemctl restart livekit-docker         # restart the whole stack
./scripts/update.sh                      # after editing templates/ or image versions
./scripts/rotate-keys.sh                 # new API key/secret (then paste them into the admin)
```

**Grafana**: <https://monitor.momoin.app> (DNS A record `monitor` → VPS IP, DNS only). User `admin`,
password `GRAFANA_ADMIN_PASSWORD` from `.env` (`grep GRAFANA /opt/livekit/.env`). Change it under
Profile → Change password after the first login.

- **Server status** (home page): UP/DOWN for LiveKit, Caddy and host metrics; rooms and people live now;
  CPU, RAM, disk, upload/download, UDP drops (must stay 0), load, TCP connections, disk I/O, uptime.
- **LiveKit — Momoin**: rooms, participants, tracks, bandwidth, NACKs (loss), RTT, jitter, join latency.

Grafana alerts (Alerting → Alert rules) can e-mail or Telegram you when LiveKit is DOWN or CPU > 85%.

**Upgrade LiveKit**: change the tag in `docker-compose.yml`, run `./scripts/update.sh` at a quiet hour
(rooms reconnect by themselves within seconds). Read the release notes first:
<https://github.com/livekit/livekit/releases>.

**Backups**: OVH automated backup covers the VPS. What matters is `/opt/livekit/.env` (keys) and
`data/caddy` (certificates; they reissue themselves anyway). Keep a copy of `.env` in your password manager.

**SSH**: once your SSH key works, set `HARDEN_SSH=1` in `.env` and rerun `./install.sh` to turn off
password login. It won't do this when no key is installed.

## Load test (before switching all users)

From another machine (not the VPS), simulate 10 rooms with 1 host + 15 viewers each:

```sh
docker run --rm livekit/livekit-cli:latest lk load-test \
  --url wss://livekit.momoin.app --api-key API... --api-secret ... \
  --room load-1 --video-publishers 1 --subscribers 15 --duration 2m
```

Run several at once with different `--room` names and watch Grafana.

## Not set up yet (add when needed)

- **Egress** (record lives / restream to a CDN for HLS): add the `livekit/egress` container; it uses the
  Redis that is already here. Plan about 1 vCPU per 720p recording, ideally on a second VPS.
- **Webhooks** (room finished → end stale streams at once): LiveKit `webhook:` block + an endpoint in the
  backend.
- **Second node / region**: same install on another VPS sharing one Redis; LiveKit spreads rooms itself.
