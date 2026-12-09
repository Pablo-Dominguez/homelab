# Homelab Architecture

> Enterprise-grade, self-hosted media and services stack. Containerized microservices with secure reverse proxy routing, real-time threat detection, encrypted VPN tunneling, DNS filtering, and financial ledger management.

_Last updated: 2026-08-02_

> **Diagrams:** [`docs/INFRASTRUCTURE.md`](docs/INFRASTRUCTURE.md) holds the Mermaid
> topology, network-membership, routing/middleware and data-flow diagrams, derived
> from the nine split compose files. This file explains the reasoning and the
> security boundaries behind them; where the two disagree, `AGENTS.md` and the
> compose files win.

---

## Network Topology

```
┌─────────────────────────────────────────────────────────────────────────┐
│                              INTERNET (WAN)                             │
│   Ports forwarded: 80/TCP, 443/TCP, 51820/UDP                           │
└────────────────────────────────┬────────────────────────────────────────┘
                                 │
                    ┌────────────▼────────────┐
                    │     Home Router         │
                    │  Port Forwarding + NAT  │
                    └────────────┬────────────┘
                                 │
                    ┌────────────▼────────────┐
                    │   Host Machine          │
                    │   192.168.1.100         │
                    │                         │
                    │  ┌───────────────────┐  │
                    │  │   DuckDNS         │  │
                    │  │   (DDNS update)   │  │
                    │  └───────────────────┘  │
                    │                         │
                    │  ┌───────────────────┐  │
                    │  │   Traefik v3.6    │  │
                    │  │   :80 → :443      │  │
                    │  │   TLS (LE)        │  │
                    │  │   Middlewares     │  │
                    │  └──────┬────────────┘  │
                    │         │               │
                    │    ┌────▼─────────────┐ │
                    │    │  CrowdSec IDS     │ │
                    │    │  (log analysis)   │ │
                    │    └──────────────────┘ │
                    │                         │
                    └─────────────────────────┘
```

### Docker Networks

| Network | Type | Purpose |
|---------|------|---------|
| `proxy_network` | Bridge | Public-facing services via Traefik |
| `docker-socket` | Internal | Socket proxy isolation (no internet access) |
| `default` | Bridge | Services needing outbound internet only |

### Network Mode: `service:gluetun`

Several media services share Gluetun's network stack, routing ALL their traffic through the VPN:

```
gluetun (VPN tunnel)
  ├── stremio-server  (network_mode: "service:gluetun")
  ├── flaresolverr    (network_mode: "service:gluetun")
  └── jackett         (network_mode: "service:gluetun")
```

This means these containers DO NOT have their own IPs — they share Gluetun's. They are only reachable through the ports Gluetun publishes.

---

## Service Catalog

### Layer 1: Ingress & Security (`docker-compose.proxy.yml`)

| Service | Image | Container | Exposure | Ports | Purpose |
|---------|-------|-----------|----------|-------|---------|
| **socket-proxy** | `tecnativa/docker-socket-proxy` | `docker-socket-proxy` | Internal only | `:2375` (docker-socket net) | Restrict Docker API access; only CONTAINERS permission granted |
| **Traefik** | `traefik:v3.6` | `traefik` | Public (ports 80, 443) | `80:80`, `443:443` | Reverse proxy, TLS termination (Let's Encrypt), routing, middleware |
| **CrowdSec** | `crowdsecurity/crowdsec` | `crowdsec` | Internal (proxy net) | `:8080` (LAPI), `:6060` (metrics) | Intrusion detection via Traefik log analysis |
| **WhoAmI** | `traefik/whoami` | `whoami` | Public (Traefik) | `:80` (internal) | Diagnostic/test service |

#### Traefik Middleware Chain

```
Request → crowdsec → ratelimit → sec-headers → auth → backend
```

| Middleware | Type | Configuration |
|-----------|------|---------------|
| `crowdsec` | Plugin bouncer | Queries CrowdSec LAPI at `crowdsec:8080`, blocks malicious IPs |
| `ratelimit` | Rate limiter | 20 req/s average, 50 burst |
| `sec-headers` | Headers | `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `STS max-age=31536000` |
| `auth` | Basic auth | Traefik basic auth via `TRAEFIK_BASIC_AUTH_USERS` env var |

#### TLS Certificates

- **Resolver**: `letsencrypt` (HTTP challenge on port 80, then redirects to 443)
- **Storage**: `/acme.json` (bind-mounted to `./traefik/acme.json`, encrypted via git-crypt)
- **Email**: `${EMAIL}` for expiry notifications
- **Trusted forwarded IPs**: All RFC1918 ranges (`127.0.0.1/32`, `172.16.0.0/12`, `192.168.0.0/16`)

#### CrowdSec Configuration

- **Collections loaded**: `crowdsecurity/traefik`, `crowdsecurity/http-cve`
- **Acquisition**: Reads Traefik access logs from `/var/log/traefik` (mount: `./traefik/logs`)
- **Database**: SQLite at `/var/lib/crowdsec/data/crowdsec.db`
- **LAPI**: Listens on `0.0.0.0:8080` — Traefik's bouncer plugin queries this
- **Online API**: Push/pull signals with CrowdSec Central API (optional)
- **Prometheus**: Metrics exposed on port 6060

---

### Layer 2: VPN & Networking (`docker-compose.vpn.yml`)

| Service | Image | Container | Exposure | Ports | Purpose |
|---------|-------|-----------|----------|-------|---------|
| **DuckDNS** | `linuxserver/duckdns` | `duckdns` | Internal | — | Dynamic DNS: keeps `${DOMAIN}` pointing to current WAN IP |
| **WireGuard** | `ghcr.io/wg-easy/wg-easy` | `wg-easy` | Public (VPN) + LAN (admin) | `51820:51820/udp`, `51821:51821/tcp` | WireGuard VPN for secure remote access |
| **Gluetun** | `qmcgaw/gluetun:latest` | `gluetun` | Public + VPN-routed | `11470`, `9117`, `8080` | OpenVPN client (Windscribe) acting as VPN gateway for media services |

#### WireGuard Details

- **VPN subnet**: `10.8.0.0/24`
- **Client DNS**: `${LOCAL_DNS_IP}` (AdGuard Home)
- **Admin UI**: Port 51821, password-protected via `WG_PASSWORD_HASH`
- **Config files**: `./wireguard/wg0.conf`, `./wireguard/wg0.json` (encrypted with git-crypt)

#### Gluetun / VPN Gateway

- **Provider**: Custom OpenVPN (Windscribe via `./windscribe.ovpn`)
- **Kill switch**: Firewall enforced — outbound only to `127.0.0.1/32,172.16.0.0/12,192.168.0.0/16,239.255.255.250/32`
- **Input ports allowed**: `11470,8080,9117,3000,8191`
- **Extra hosts**: `example.duckdns.org` → `192.168.1.100` (local resolution bypass)
- **Health check**: Built-in Gluetun healthcheck ensures VPN tunnel is established
- **Capabilities**: `NET_ADMIN` for iptables/nftables manipulation

---

### Layer 3: Media & Streaming (`docker-compose.media.yml`)

| Service | Image | Container | Exposure | Ports (via gluetun) | Purpose |
|---------|-------|-----------|----------|---------------------|---------|
| **Stremio** | Custom (`Dockerfile`) | `stremio-server` | Public (Traefik, via gluetun) | `11470` | Media streaming server with hardware transcoding |
| **FlareSolverr** | `ghcr.io/flaresolverr/flaresolverr` | `flaresolverr` | Internal (via gluetun) | — | Cloudflare challenge solver for Jackett indexers |
| **Jackett** | `lscr.io/linuxserver/jackett` | `jackett` | Public (N1⚠️, via gluetun) | `9117` | Torrent indexer aggregator |
| **Comet** | `g0ldyy/comet:latest` | `comet` | Public (Traefik) | `3000` | Stremio addon providing Jackett search results |
| **Komga** | `gotson/komga:latest` | `komga` | LAN only | `8081:25600` | Comic/manga media server |

#### Custom Stremio Docker Image

Built from `./Dockerfile` (inherits `tsaridas/stremio-docker:latest`):
- Pins Alpine 3.20 for driver/library compatibility
- Adds AMD GPU drivers: `mesa-va-gallium`, `mesa-dri-gallium`, `libva-utils`
- Adds `ffmpeg` with VA-API support
- Hardware passthrough: `/dev/dri` and `/dev/kfd`
- VA-API driver: `radeonsi`, render node: `renderD128`

#### Media Data Flow

```
Stremio Client App
       │
       ▼
Traefik (TLS termination)
       │
       ▼
stremio-server (port 11470)
  ├── Local cache: ./stremio-data
  ├── Transcoder: FFmpeg + VA-API (AMD GPU)
  │
  ▼
Comet addon (port 3000)
  └── Jackett (port 9117, via gluetun)
        └── FlareSolverr (bypass Cloudflare)
              └── Internet (via Windscribe VPN)
```

---

### Layer 4: DNS & Ad-Blocking (`docker-compose.home.yml`)

| Service | Image | Container | Exposure | Ports | Purpose |
|---------|-------|-----------|----------|-------|---------|
| **AdGuard Home** | `adguard/adguardhome` | `adguardhome` | LAN | `53:53` (TCP+UDP), `3002:80` (admin) | DNS server with ad/tracker blocking |

#### AdGuard Home Details

- **DNS**: Listens on port 53 (TCP+UDP) for all network clients
- **Admin dashboard**: Port 3002 (HTTP, LAN only)
- **Setup wizard**: Port 3001 (should be removed post-setup — see SECURITY.md N4)
- **Config**: `./adguard/conf/AdGuardHome.yaml`, data in `./adguard/work/`

---

### Layer 5: Dashboard & Management (`docker-compose.home.yml`)

| Service | Image | Container | Exposure | Ports | Purpose |
|---------|-------|-----------|----------|-------|---------|
| **Homepage** | `ghcr.io/gethomepage/homepage:latest` | `homepage` | LAN only | `3005:3000` | Service dashboard with widgets and bookmarks |
| **Portainer** | `portainer/portainer-ce:latest` | `portainer` | LAN only | `9000:9000` | Docker container management UI |
| **Doku** | `amerkurev/doku:latest` | `doku` | LAN only | `9090:9090` | Docker disk usage analyzer |
| **Baobab** | custom (`./baobab/Dockerfile`) | `baobab-web` | Public (Traefik, restricted) | `:5800` (internal) | GNOME Disk Usage Analyzer web GUI over the host paths mounted read-only under `/storage` |

#### LAN-Only Services (No Traefik Labels)

These services intentionally have NO Traefik labels. They are accessible only on the local network via their published ports. Ensure host firewall (UFW) blocks these ports from WAN.

| Service | Port | Access Method |
|---------|------|---------------|
| Homepage | `3005` | `http://192.168.1.100:3005` |
| Portainer | `9000` | `http://192.168.1.100:9000` |
| Doku | `9090` | `http://192.168.1.100:9090` |
| AdGuard | `3002` | `http://192.168.1.100:3002` |
| Komga | `8081` | `http://192.168.1.100:8081` |
| WireGuard Admin | `51821` | `http://192.168.1.100:51821` |

---

### Layer 6: Financial & Services (`docker-compose.services.yml`)

| Service | Image | Container | Exposure | Ports | Purpose |
|---------|-------|-----------|----------|-------|---------|
| **Fava** | `yegle/fava` | `fava` | Public (Traefik, restricted) | `:5000` (internal) | Beancount ledger web UI |
| **Price Fetcher** | `python:3.11-slim` | `price-fetcher` | Internal | — | Fetches investment prices from Yahoo Finance daily |

#### Fava Access Control

Fava has the strictest security chain in the homelab:

```
fava-local-only → auth → sec-headers → crowdsec
```

| Layer | Configuration | Effect |
|-------|---------------|--------|
| `fava-local-only` (IP allowlist) | `127.0.0.1/32,192.168.0.0/16,10.8.0.0/24,172.16.0.0/12` | Blocks ALL traffic except LAN, WireGuard VPN, and Docker networks |
| `auth` | Traefik basic auth | Password prompt before any page loads |
| `sec-headers` | Security headers | Frame denial, XSS protection, HSTS |
| `crowdsec` | Bouncer plugin | Blocks malicious IPs after detection |

#### Price Fetcher

- **Frequency**: Every 24 hours
- **Funds tracked**: MSCIG (`0P0001XF40.F`), VSC (`0P0000XR9M.F`), VEU (`0P00000RN9.F`)
- **Output**: `./bean_folder/prices.bean` (Beancount format)
- **Ownership**: Chowned to `1000:1000` after each write
- **⚠️ Warning**: Runs as root (see SECURITY.md H1)

---

### Layer 7: Home Automation (`docker-compose.homeassistant.yml`)

| Service | Image | Container | Exposure | Ports | Purpose |
|---------|-------|-----------|----------|-------|---------|
| **Home Assistant** | `ghcr.io/home-assistant/home-assistant:2026.11.3` (pinned) | `homeassistant` | LAN + WireGuard only (Traefik, own login) | `:8123` (internal) | Home automation hub: dashboards, automations, integrations |

#### Home Assistant Access Control

```
homeassistant-local-only → crowdsec → ratelimit-gui → sec-headers
```

| Layer | Configuration | Effect |
|-------|---------------|--------|
| `homeassistant-local-only` (IP allowlist) | `127.0.0.1/32,192.168.0.0/16,10.8.0.0/24,172.16.0.0/12` | LAN, WireGuard and Docker only; a WAN-sourced request is answered `403` |
| *(no `auth`)* | — | HA's own login is the control. The iOS/Android companion apps cannot answer an HTTP basic-auth challenge, so an `auth` middleware breaks them while a browser still works (same rule as Nextcloud, Komga and Stremio's API router) |
| `ratelimit-gui` | `average=150`, `burst=300` | Sized for a cold frontend load — dozens of JS chunks in a burst, then the `/api/websocket` upgrade. The shared `ratelimit` (`average=20`) would answer that handshake `429`, exactly as it did for baobab's noVNC handshake (T6) |
| `sec-headers` | Security headers | HSTS, nosniff, `frameDeny`, `permissionsPolicy` without geolocation/microphone/camera |

- **State**: `${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}` → `/config`, on the data drive and **outside the repo** — the image runs as root, and `.storage/` holds the owner account and its tokens. `./scripts/start-homelab.sh` preflights the path like the Immich ones **and** its owner: the container is root with `cap_drop: ALL`, so it has no `CAP_DAC_OVERRIDE` and needs a root-owned directory (a user-owned one gives `PermissionError: /config/.ha_run.lock` + restart loop — the 2026-11-28 first deploy).
- **Hardening**: `cap_drop: ALL` + `cap_add: NET_RAW` (ICMP-based integrations need raw sockets), `security_opt: no-new-privileges`, memory `1G`. Not privileged and not `network_mode: host`, unlike upstream's compose example. **No `init: true`**: the image is s6-overlay based and its PID-1 shim aborts with `s6-overlay-suexec: fatal: can only run as pid 1` (exit 100, restart loop) when tini owns PID 1 — verified 2026-11-28. `tests/status/test_homeassistant.sh` asserts both (no docker-init, and `Path` is the image's own `/init`).
- **Healthcheck**: the image ships none; the compose probe reads `/manifest.json` with `python3` (the image has no reliable curl/wget) and `start_period: 120s` covers the first boot.
- **Reverse-proxy config**: HA 2026.11 keeps its HTTP settings in `/config/.storage/http` — the `http:` YAML block is imported **once** and then ignored, and a staged config is a five-minute trial that auto-reverts. `./scripts/start-homelab.sh` writes the `stable` slot (`use_x_forwarded_for: true`, `trusted_proxies: [172.16.0.0/12]`), which is mandatory: Traefik sends `X-Forwarded-For`, and without it HA answers **every** proxied request with `400: Bad Request`. `tests/status/test_homeassistant.sh` asserts the store, not the YAML.
- **Manual follow-ups**: `devices:` + `group_add` for a Zigbee/Z-Wave USB stick; change the HTTP settings through Settings → System → Network, never in `configuration.yaml`. See AGENTS.md.

---

### Layer 8: Disabled / Pending

None. `baobab-web` was enabled behind Traefik on `${BAOBAB_DOMAIN}` — see Layer 5 and SECURITY.md C4/C5.

---

## Data Flow: Complete Request Lifecycle

```
1. Client (browser/app)
       │
       ▼
2. Router (port 443 forwarded to host:443)
       │
       ▼
3. Traefik (entrypoint websecure, TLS termination)
       │
       ├── Check with CrowdSec → IP banned? → Block (403)
       │
       ├── Rate limit check → exceeded? → 429
       │
       ├── Security headers added
       │
       ├── Authentication (basic auth)
       │       │
       │       └── (Fava only) IP allowlist check
       │
       ▼
4. Route to backend service
       │
       ├── /dashboard/* → Traefik API (dashboard)
       ├── /whoami → whoami container
       ├── ${STREMIO_DOMAIN} → gluetun → stremio-server:11470
       ├── ${STREAMING_DOMAIN} → gluetun → stremio-server:11470
       ├── ${STREMIO_JACKETT_DOMAIN} → comet:3000
       ├── ${FAVA_DOMAIN} → fava:5000
       ├── ${HOMEASSISTANT_DOMAIN} → homeassistant:8123
       ├── ${BAOBAB_DOMAIN} → baobab-web:5800
       └── *.${DOMAIN} → (varies per service)
```

---

## Volume Mounts & Persistent Data

| Host Path | Container Path | Service | R/W | Notes |
|-----------|---------------|---------|-----|-------|
| `./traefik/acme.json` | `/acme.json` | traefik | RW | TLS certs (git-crypt encrypted) |
| `./traefik/logs` | `/var/log/traefik` | traefik | RW | Access logs (read by CrowdSec) |
| `./crowdsec/data` | `/var/lib/crowdsec/data` | crowdsec | RW | SQLite DB, decisions |
| `./crowdsec/config` | `/etc/crowdsec` | crowdsec | RW | Config files (git-crypt for creds) |
| `./windscribe.ovpn` | `/gluetun/custom.conf` | gluetun | RO | VPN config (git-crypt encrypted) |
| `./wireguard` | `/etc/wireguard` | wg-easy | RW | WireGuard keys (git-crypt encrypted) |
| `./stremio-data` | `/root/.stremio-server` | stremio | RW | Server settings, cache |
| `./jackett-data` | `/config` | jackett | RW | Indexer config, API keys |
| `./comet-data` | `/app/data` | comet | RW | Comet database |
| `./komga/books` | `/books` | komga | RO | Comic/manga library |
| `./komga/config` | `/config` | komga | RW | Komga settings |
| `./adguard/work` | `/opt/adguardhome/work` | adguardhome | RW | Query logs, stats |
| `./adguard/conf` | `/opt/adguardhome/conf` | adguardhome | RW | AdGuard config (git-crypt encrypted) |
| `./homepage/config` | `/app/config` | homepage | RW | Dashboard config (git-crypt encrypted) |
| `/var/run/docker.sock` | `/var/run/docker.sock` | socket-proxy | RO | Docker API access |
| `/var/run/docker.sock` | `/var/run/docker.sock` | portainer | RW | Direct Docker API (⚠️ bypasses proxy) |
| `/var/run/docker.sock` | `/var/run/docker.sock` | doku | RO | Docker disk usage analysis |
| `/var/lib/docker` | `/hostroot/var/lib/docker` | doku | RO | Docker data for disk usage calc |
| `./baobab/config` | `/config` | baobab-web | RW | GUI window/config state of the disk analyzer |
| `/home/<user>/{Videos,Documents,Downloads,Pictures,Music,Public,Desktop,Calibre Library,snap,.cache,.vscode,.vscode-server}` | `/storage/home/*` | baobab-web | RO | Curated home trees analysed by baobab; C4: the credential dirs (`.ssh`, `.gnupg`, `.pki`, `.docker`, `.config`, `.local`) and history files are not mounted |
| `/mnt/disk1` | `/storage/disk1` | baobab-web | RO | Data drive analysed by baobab |
| `/mnt/disk2` | `/storage/disk2` | baobab-web | RO | Data drive analysed by baobab |
| `/var/log` | `/storage/log` | baobab-web | RO | Log directory analysed by baobab |
| `/dev/dri` | `/dev/dri` | stremio | RW | AMD GPU for transcoding |
| `/dev/kfd` | `/dev/kfd` | stremio | RW | AMD GPU compute |
| `/dev/net/tun` | `/dev/net/tun` | gluetun | RW | VPN tunnel device |
| `./bean_folder` | `/app/data` | fava | RW | Beancount ledger files |
| `./portainer/data` | `/data` | portainer | RW | Portainer state |
| `${IMMICH_UPLOAD_LOCATION:-/mnt/disk1/immich}` | `/usr/src/app/upload` | immich-server | RW | Immich upload root on the `sda1` data drive (`/mnt/disk1`). Immich creates `library/`, `upload/`, `thumbs/`, `encoded-video/`, `profile/`, `backups/` inside it |
| `/mnt/disk1/external_libraries` | `/mnt/external` | immich-server | RO | Pre-existing photo collections indexed in place as Immich External Libraries |
| `${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}` | `/config` | homeassistant | RW | Full HA state on the data drive and outside the repo: `configuration.yaml`, `.storage/` (owner account + tokens), recorder DB, `custom_components/`, `www/`. The image runs as root, hence not under the checkout — and the directory must be root-owned, because `cap_drop: ALL` removes `CAP_DAC_OVERRIDE` |
| `/etc/localtime` | `/etc/localtime` | homeassistant | RO | Host timezone file, so recorder timestamps match `TZ` |

---

## Security Trust Boundaries

```
┌──────────────────────────────────────────────────┐
│                   PUBLIC (WAN)                    │
│  - Traefik ports 80, 443                         │
│  - WireGuard port 51820                          │
│  - Stremio, Comet, Fava via Traefik              │
│  - Jackett (⚠️ directly via gluetun, port 9117)  │
│  - Stremio addon (⚠️ directly via gluetun, 8080) │
├──────────────────────────────────────────────────┤
│              AUTHENTICATED (Traefik)              │
│  - Basic auth + CrowdSec + rate limit            │
│  - HTTP→HTTPS enforced                           │
├──────────────────────────────────────────────────┤
│           RESTRICTED (IP Allowlist)               │
│  - Fava: LAN + WireGuard VPN only                │
├──────────────────────────────────────────────────┤
│                 VPN (Gluetun)                     │
│  - All media torrent traffic anonymized          │
│  - Kill switch prevents leaks                    │
├──────────────────────────────────────────────────┤
│                LOCAL LAN ONLY                     │
│  - Homepage, Portainer, Doku, AdGuard, Komga     │
│  - WireGuard admin UI                            │
├──────────────────────────────────────────────────┤
│              INTERNAL (Docker Net)                │
│  - docker-socket-proxy (docker-socket net)       │
│  - CrowdSec LAPI (proxy net, internal)           │
│  - Inter-service communication                   │
└──────────────────────────────────────────────────┘
```

---

## Known Issues & Exposures

See [SECURITY.md](SECURITY.md) for the full security audit. Key open items:

| ID | Severity | Description |
|----|----------|-------------|
| C1 | High | Portainer mounts Docker socket directly (bypasses proxy) |
| N1 | High | Jackett (9117) and Stremio addon (8080) exposed directly via gluetun, bypassing Traefik auth |
| N2 | High | Comet has no auth middleware |
| N3 | Medium | WireGuard admin UI published with no LAN restriction |
| N4 | Medium | AdGuard setup wizard port 3001 still published |
| N5 | Medium | Traefik dashboard has no IP allowlist |
| T2 | Medium | `trustedips` covers all RFC1918 — any container can forge `X-Forwarded-For` |
| T3 | Medium | CORS wildcard on Stremio headers |
| H1 | Medium | Price fetcher runs as root |
| H2 | Low | Several services use `:latest` tags |

---

## Startup Sequence

1. `docker compose -f docker-compose.base.yml -f docker-compose.proxy.yml ... up -d`
2. `docker-compose.base.yml` — Creates networks (`proxy`, `docker-socket`)
3. `docker-compose.proxy.yml` — Starts socket-proxy, Traefik, CrowdSec
4. `docker-compose.vpn.yml` — Starts DuckDNS, WireGuard, Gluetun
5. `docker-compose.media.yml` — Starts Stremio (depends on Gluetun healthy), FlareSolverr, Jackett, Comet, Komga
6. `docker-compose.home.yml` — Starts AdGuard, Homepage, Portainer, Doku, Baobab
7. `docker-compose.services.yml` — Starts Price Fetcher, then Fava (depends on Price Fetcher)
8. `docker-compose.immich.yml` — Starts Immich (Postgres/Redis on the internal `backend-immich`)
9. `docker-compose.nextcloud.yml` — Starts Nextcloud (Postgres/Redis on the internal `backend-nextcloud`)
10. `docker-compose.homeassistant.yml` — Starts Home Assistant (state on `${HOMEASSISTANT_CONFIG_DIR}`)

Full start: `bash scripts/start-homelab.sh` — also generates `docker-compose.full.yml` as a merged backup.

---

## Testing

See [`tests/status/`](tests/status/) for the full test suite. Run all tests:

```bash
bash tests/status/run_all.sh
```

Or individual services:

```bash
bash tests/status/run_all.sh --service crowdsec
```
