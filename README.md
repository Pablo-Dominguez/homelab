# Homelab

[![CI](https://github.com/Pablo-Dominguez/homelab/actions/workflows/ci.yml/badge.svg)](https://github.com/Pablo-Dominguez/homelab/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A single-host homelab orchestrated with Docker Compose: media streaming behind a
VPN tunnel, DNS + ad blocking, a Traefik/CrowdSec edge, home automation and a
Beancount ledger — with the operational knowledge (preflight checks, status
tests, security audits) kept in the repository instead of in someone's head.

> **Read this first — it is a reference deployment, not a distribution.** It
> describes *one* host: a LAN address of `192.168.1.100`, DuckDNS names under
> `example.duckdns.org`, data drives at `/mnt/disk1` and `/mnt/disk2`, a
> `/srv/baobab` scan anchor, and UFW on the host. Everything that identifies a
> real deployment has been replaced by those placeholders; secrets are tracked
> as git-crypt ciphertext, so a clone without the key cannot start the stack
> (`env.example` is the template to fill in instead). The numbered steps below
> are the order the author actually deployed it in, not a supported installer.
> [AGENTS.md](AGENTS.md) is the current, maintained description of how the stack
> fits together — where this file and AGENTS.md disagree, AGENTS.md wins.
> Services that index or stream media run inside a VPN tunnel by design; what
> you route through them is your own responsibility.

**Table of Contents:**
- [Architecture Overview](#architecture-overview)
- [Prerequisites](#prerequisites)
- [Step 1: Pre-Deployment Network Setup](#step-1-pre-deployment-network-setup)
- [Step 2: ISP & WAN Configuration](#step-2-isp--wan-configuration)
- [Step 3: Dynamic DNS (DuckDNS)](#step-3-dynamic-dns-duckdns)
- [Step 4: VPN Configuration (Gluetun)](#step-4-vpn-configuration-gluetun)
- [Step 5: SSL/Let's Encrypt Preparation](#step-5-ssllets-encrypt-preparation)
- [Step 6: Environment Variables Setup](#step-6-environment-variables-setup)
- [Step 7: Initial Deployment](#step-7-initial-deployment)
- [Step 8: Post-Deployment Configuration](#step-8-post-deployment-configuration)
- [Step 9: Service-Specific Setup](#step-9-service-specific-setup)
- [Step 10: Accessing Services](#step-10-accessing-services)
- [Repository Layout & Host Utilities](#repository-layout--host-utilities)
- [Testing](#testing)
- [Troubleshooting](#troubleshooting)
- [Security & Vulnerability Management](#security--vulnerability-management)
- [Migrating to a New Server](#migrating-to-a-new-server)

---

## Architecture Overview

> **Full architecture documentation:** See [ARCHITECTURE.md](ARCHITECTURE.md) for detailed network topology, data flows, trust boundaries, volume mounts, and security layers.

This stack comprises 29 containerized services organized into functional layers:

| **Layer** | **Services** | **Purpose** |
|-----------|-------------|-----------|
| **Ingress & Security** | Traefik, Socket Proxy, CrowdSec | Reverse proxy, container isolation, threat detection |
| **VPN & Networking** | WireGuard (wg-easy), Gluetun, DuckDNS | Encrypted tunneling, remote access, DDNS |
| **Streaming** | Stremio, FlareSolverr, Jackett, Comet, Komga | Media delivery with VPN egress + hardware transcoding |
| **DNS & Ad-Blocking** | AdGuard Home | DNS filtering, ad removal |
| **Dashboard & Management** | Homepage, Portainer, Doku, Baobab | UI for services, container orchestration, disk usage |
| **Photos & Cloud** | Immich (server, ML, Postgres, Redis), Nextcloud (app, Postgres, Redis) | Photo library, file sync |
| **Home Automation** | Home Assistant | Automation hub |
| **Finance & Web** | Fava, Price Fetcher, Markets, personal-site (web + contact) | Beancount ledger with automated prices, portfolio dashboard, public site |

**Network Topology:**
```
Internet (WAN)
    ↓
    [Router — Port Forwarding: 80, 443, 51820]
    ↓
    [Host Machine — ${LOCAL_DNS_IP:-192.168.1.100}]
    ├── [proxy] network — Traefik, CrowdSec, public-facing services
    ├── [docker-socket] network — Socket Proxy (internal only)
    └── [gluetun] stack — Stremio, Jackett, FlareSolverr (VPN-routed)
```

---

## Prerequisites

### Hardware Requirements
- **CPU:** 4+ cores (Intel/AMD) or ARM64 (Raspberry Pi 4+)
- **RAM:** 8GB minimum (12GB+ recommended)
- **Storage:** 50GB+ SSD (faster container I/O)
- **Network:** Gigabit Ethernet (or 5GHz WiFi at minimum)

### Software Requirements
- **OS:** Ubuntu 20.04+, Debian 11+, or similar Linux distribution
- **Docker:** 20.10+
- **Docker Compose:** 2.0+ (using `compose` as a subcommand, not `docker-compose`)
- **Utilities:** `curl`, `htpasswd` (Apache Utilities), `sudo`

### Accounts & Subscriptions
- [DuckDNS](https://www.duckdns.org/) account (free)
- VPN provider with OpenVPN/WireGuard (Windscribe, Mullvad, Proton, etc.) - $2-5/month or free trials
- (Optional) Cloudflare WARP for fallback VPN

---

## Step 1: Pre-Deployment Network Setup

### 1.1 Assign Static Local IP (DHCP Reservation)

Your server must have a fixed IP so port forwarding rules don't break on reboot.

1. Log into your router admin panel (usually `<ROUTER_IP>` or similar):
   - Check your router model for default gateway address
   - Examples: Fritzbox, Digi, Orange routers all differ in interface

2. Find your server's MAC address:
   ```bash
   ip link show | grep -E "link/ether"
   ```

3. Bind the MAC address to **<LOCAL_SERVER_IP>** (or your preferred IP):
   - Some routers call it "DHCP Reservation" or "Static DHCP"
   - Save/Apply the settings

4. Verify on your server:
   ```bash
   hostname -I
   # Should show: <LOCAL_SERVER_IP> <OTHER_IPS> (one or both)
   ```

### 1.2 Check for ISP CGNAT (Critical!)

Most residential ISP connections in Spain (Digi, Orange) use **Carrier-Grade NAT (CGNAT)**, which makes your home invisible to the internet. Before proceeding, verify your WAN type.

1. Check your current public IP:
   ```bash
   curl ifconfig.me
   # Output: e.g., <YOUR_PUBLIC_IP>
   ```

2. Log into your router and check the **WAN IP** (usually under `Status` or `Internet` tab):
   - If WAN IP **matches** the `ifconfig.me` output → **Not behind CGNAT** ✅
   - If WAN IP **differs** (e.g., 100.64.0.0/10 range) → **Behind CGNAT** ⚠️

3. **If behind CGNAT:**
   - Contact your ISP support and request removal from CGNAT
   - This is a free service; ISP usually applies it within 24-48 hours
   - Verify again after the ISP makes changes

---

## Step 2: ISP & WAN Configuration

### 2.1 Port Forwarding (Router Setup)

Once you have a public IP, configure your router to forward traffic to your server:

**Ports to Forward:**

| **Port** | **Protocol** | **Destination IP** | **Destination Port** | **Purpose** |
|----------|-------------|-------------------|-------------------|-----------|
| 80       | TCP         | <LOCAL_SERVER_IP> | 80                | HTTP (Let's Encrypt verification) |
| 443      | TCP         | <LOCAL_SERVER_IP> | 443               | HTTPS (all secure traffic) |
| 51820    | UDP         | <LOCAL_SERVER_IP> | 51820             | WireGuard VPN tunnel |

**Steps (Generic Router):**
1. Navigate to **Port Forwarding** or **Virtual Server** section
2. For each port above, create a rule with the destination IP (`<LOCAL_SERVER_IP>`) and port
3. Save and apply changes
4. **Test:** From your phone (on mobile data, not WiFi):
   ```bash
   curl http://<YOUR_PUBLIC_IP>:80
   ```
   You should see a redirect or timeout (not "Connection refused").

### 2.2 Firewall Rules (Host Machine)

Open the local firewall to allow Docker services:

```bash
# Enable UFW if not already running
sudo ufw enable

# Allow essential ports
sudo ufw allow 80/tcp    # HTTP
sudo ufw allow 443/tcp   # HTTPS
sudo ufw allow 51820/udp # WireGuard

# View rules
sudo ufw status

# Reload
sudo ufw reload
```

---

## Step 3: Dynamic DNS (DuckDNS)

Since residential IPs change periodically, **DDNS** keeps your external hostname updated automatically.

### 3.1 Create DuckDNS Account

1. Visit [https://www.duckdns.org/](https://www.duckdns.org/)
2. Sign up (login with Google, GitHub, etc.)
3. Create a new hostname (e.g., `<YOUR_SUBDOMAIN>`)
   - Full domain: `<YOUR_DDNS_DOMAIN>`
4. Copy your **Token** (a long random string)

### 3.2 Add to `.env`

Create a `.env` file in the repo root with your configuration values:

```bash
# .env (template)
DOMAIN=<YOUR_DDNS_DOMAIN>
STREAMING_DOMAIN=<STREAMING_DOMAIN>
STREMIO_DOMAIN=<STREMIO_DOMAIN>
STREMIO_JACKETT_DOMAIN=<COMET_DOMAIN>

DUCKDNS_SUBDOMAINS=<YOUR_SUBDOMAIN>
DUCKDNS_TOKEN=<YOUR_DUCKDNS_TOKEN>

# Email for Let's Encrypt certificate notifications
EMAIL=<YOUR_EMAIL>

# ISP/Network setup
LOCAL_DNS_IP=<LOCAL_SERVER_IP>

# Redis auth for Immich (required — start-homelab.sh refuses to start without it)
# Generate with: openssl rand -base64 32
REDIS_PASSWORD=<RANDOM_PASSWORD>
```

### 3.3 Verify DDNS

Test from your server:
```bash
curl https://www.duckdns.org/update?domains=<YOUR_SUBDOMAIN>&token=<YOUR_DUCKDNS_TOKEN>&ip=
# Expected output: OK
```

The DuckDNS container will do this automatically every 5 minutes.

---

## Step 4: VPN Configuration (Gluetun)

Gluetun creates a **VPN tunnel** for services like Stremio, Jackett, and FlareSolverr, so their traffic — including the BitTorrent traffic Stremio's streaming server generates — leaves the host through the VPN provider rather than the ISP connection.

### 4.1 Obtain VPN Credentials

**Option A: Windscribe (Recommended)**
1. Visit [https://windscribe.com/](https://windscribe.com/) and create an account
2. Download your OpenVPN configuration file (`.ovpn`)
3. Download your OpenVPN credentials (username/password)

**Option B: Proton VPN Free**
1. Create account at [https://protonvpn.com/](https://protonvpn.com/)
2. Download OpenVPN config for a VPN server

**Option C: Mullvad (No-Auth)**
1. Download OpenVPN config from [https://mullvad.net/](https://mullvad.net/)
2. No credentials needed

### 4.2 Place VPN Config in Repo

```bash
# Copy your .ovpn file to the repo root
cp ~/Downloads/<YOUR_VPN_PROVIDER>.ovpn /path/to/homelab/<YOUR_VPN_PROVIDER>.ovpn

# Store credentials (Gluetun reads these from environment)
# Already handled in docker-compose.yml via OPENVPN_USER and OPENVPN_PASSWORD
```

### 4.3 Update `.env` with VPN Credentials

```bash
# .env (add these, adjust provider name as needed)
OPENVPN_USER=<YOUR_VPN_USERNAME>
OPENVPN_PASSWORD=<YOUR_VPN_PASSWORD>
```

---

## Step 5: SSL/Let's Encrypt Preparation

Traefik will automatically obtain SSL certificates from Let's Encrypt via HTTP challenge.

### 5.1 Create Traefik Config Directories & Permissions

```bash
# Create necessary directories
mkdir -p ./traefik/logs
mkdir -p ./crowdsec/data
mkdir -p ./crowdsec/config

# Create empty acme.json (Traefik's certificate store)
sudo touch ./traefik/acme.json

# Lock down permissions (CRITICAL - Traefik won't start without this)
sudo chmod 600 ./traefik/acme.json

# Allow your user to modify logs
sudo chown -R $USER:$USER ./traefik ./crowdsec
```

### 5.2 Verify Let's Encrypt Account Limits

Let's Encrypt has rate limits (50 certificates per registered domain per week). To avoid hitting them:

1. Check your domain's current certificate count:
   ```bash
   curl https://crt.sh/?q=%.<YOUR_DDNS_DOMAIN>\&output=json | jq length
   ```

2. If migrating from another server, **preserve the old `traefik/acme.json`** file to keep existing certificates and avoid rate-limiting.

---

## Step 6: Environment Variables Setup

`env.example` is the template — a complete, documented list of every variable the
stack reads. Copy it, then replace the placeholders:

```bash
cp env.example .env
$EDITOR .env
```

Nothing in `env.example` is a secret, and `.github/workflows/ci.yml` interpolates
the nine compose files against it on every push, so the template cannot silently
fall behind the services.

Variables that are **required** (written `${VAR:?…}` in a compose file, so
`docker compose` refuses to interpolate without them):

| Variable | What it is for |
|---|---|
| `DOMAIN` | DuckDNS apex that owns the Nextcloud router and the Traefik dashboard |
| `STREAMING_DOMAIN` | Base of the admin UIs (`portainer.`, `adguard.`, `komga.`, `wg.`) and of the nested defaults (`markets.`, `portfolio.`, `homeassistant.`) |
| `STREMIO_DOMAIN`, `STREMIO_JACKETT_DOMAIN`, `FAVA_DOMAIN`, `IMMICH_DOMAIN`, `BAOBAB_DOMAIN` | Per-service hostnames; each gets its own certificate from the same ACME resolver |
| `LOCAL_DNS_IP` / `HOMELAB_HOST_IP` | This host's LAN address — AdGuard's wildcard rewrite target, `HOMEPAGE_ALLOWED_HOSTS`, gluetun's `extra_hosts` and the preflight checks |
| `HOMELAB_HOME_DIR` | Home directory whose curated trees are mounted read-only into `baobab-web` (`$HOMELAB_HOME_DIR/Videos` → `/storage/home/Videos`, …). Never mount all of `$HOME`; see SECURITY.md |
| `DUCKDNS_TOKEN`, `DUCKDNS_SUBDOMAINS` | DuckDNS API token and the subnames kept pointed at the WAN IP |
| `EMAIL` | ACME (Let's Encrypt) registration address |
| `TRAEFIK_BASIC_AUTH_USERS` | `htpasswd -nbB user 'password'` with every `$` doubled (Compose escaping) |
| `WG_PASSWORD_HASH` | wg-easy admin password: `docker run --rm ghcr.io/wg-easy/wg-easy:14 wgpw 'password'` (doubled `$` again) |
| `REDIS_PASSWORD` | `immich-redis` runs `--requirepass`; generate with `openssl rand -base64 32` |
| `CROWDSEC_API_KEY`, `PUBLIC_API_TOKEN`, `CONFIGURE_PAGE_PASSWORD`, `INDEXER_MANAGER_API_KEY`, `IMMICH_DB_PASSWORD`, `NEXTCLOUD_DB_PASSWORD` | Service secrets, generated in Steps 8–9 |

Optional values (unset ⇒ derived): `ADMIN_DOMAIN`, `MARKETS_DOMAIN`,
`PERSONAL_SITE_DOMAIN`, `HOMEASSISTANT_DOMAIN`, `PERSONAL_SITE_URL`, the
`*_DATA_DIR`/`*_STATE_DIR` paths and the `PERSONAL_SITE_SMTP_*` block.

> **Do not add `.env` to `.gitignore` in this repo.** It is tracked *encrypted*
> with git-crypt (see `.gitattributes`), which is what makes a clone
> redeployable: `git add .env` re-encrypts it on the way into the index, and a
> locked worktree only ever sees ciphertext. If you fork this for your own
> deployment, either keep the git-crypt attribute (and never commit the key) or
> drop the attribute and keep `.env` local — never commit it in plaintext.

---

## Step 7: Initial Deployment

### 7.1 Pre-Flight Checks

```bash
# Ensure Docker daemon is running
sudo systemctl status docker

# Verify Docker Compose version (v2.0+)
docker compose version

# Check available disk space
df -h .

# Ensure ports are free
sudo lsof -i :80,443,51820
# Should return empty (or only show expected services)
```

### 7.2 Clone Repository & Install

```bash
git clone <your-repo-url> ~/homelab
cd ~/homelab

# IMPORTANT: Unlock secrets first (git-crypt)
# The repo tracks .env, traefik/acme.json, wireguard/*, etc. encrypted with git-crypt.
# Run: git-crypt unlock /path/to/secret.key   (requires git-crypt installed + the key)
git-crypt unlock /path/to/secret.key

# Verify structure
ls -la
# Should show: the nine docker-compose.*.yml files, Dockerfile, .env,
#              windscribe.ovpn, README.md, and the directories scripts/, audit/,
#              tests/, docs/, markets/, personal-site/, price-fetcher/, etc.
```

> **No key?** Without the git-crypt key you cannot decrypt `.env`, so the stack
> cannot start. Copy `env.example` to `.env` and fill in your own values instead;
> the secret files it protects (`traefik/acme.json`, `wireguard/*`,
> `adguard/conf/*`, …) are then generated on first run rather than restored.

### 7.3 Pull Docker Images

```bash
# The stack is split across 9 compose files whose merge order lives in exactly
# one place, scripts/lib/compose.sh. Source it instead of repeating the flags:
source scripts/lib/compose.sh
echo "${HOMELAB_COMPOSE_FILES[@]}"      # base proxy vpn media home services immich nextcloud homeassistant

sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" pull
# Downloads all images (may take 5-15 minutes on first run)

# The same library drives up/down, and ./scripts/start-homelab.sh does the pull for you:
./scripts/start-homelab.sh
```

### 7.4 Launch the Stack

```bash
# Start all services in the background (pulls, preflights, then `up -d`)
# IMPORTANT: .env must be decrypted first (git-crypt unlock), or be your own copy
./scripts/start-homelab.sh

# Watch logs (Ctrl+C to exit)
source scripts/lib/compose.sh
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" logs -f

# Check all services are running
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" ps
# All containers should show "Up" status
```

**Note:** `docker-compose.full.yml` is generated by `./scripts/start-homelab.sh` for
reference and is **gitignored** — never edit it directly, edit the nine split
files and regenerate.

**Expected startup time:** 30-60 seconds for most services, up to 2-3 minutes for Stremio.

---

## Step 8: Post-Deployment Configuration

### 8.1 Generate CrowdSec Bouncer API Key

CrowdSec acts as an IDS (Intrusion Detection System). Traefik uses its API to block malicious traffic.

```bash
# Wait 30 seconds for CrowdSec to fully initialize
sleep 30

# Generate a bouncer token
sudo docker exec crowdsec cscli bouncers add traefik-bouncer

# Output example:
# ⚠️  API key for bouncer 'traefik-bouncer': 1234567890abcdef1234567890abcdef
```

**Add to `.env`:**
```bash
CROWDSEC_API_KEY=1234567890abcdef1234567890abcdef
```

**Restart Traefik to pick up the key:**
```bash
sudo docker compose restart traefik
```

### 8.2 Generate Traefik Basic Auth Credentials

Traefik's dashboard and API require HTTP Basic Auth. Generate a password hash:

```bash
# Install htpasswd if missing
sudo apt install apache2-utils

# Generate hash (replace "admin" and "YourPassword123" with your credentials)
echo $(htpasswd -nb admin YourPassword123) | sed -e s/\\$/\\$\\$/g

# Example output:
# admin:$$2y$$10$$1234567890abcdefghijklmnopqrstuv
```

**Add to `.env`:**
```bash
TRAEFIK_BASIC_AUTH_USERS=admin:$$2y$$10$$1234567890abcdefghijklmnopqrstuv
```

**Update `docker-compose.yml`:**
Replace the placeholder in the Traefik labels:
```yaml
- "traefik.http.middlewares.auth.basicauth.users=${TRAEFIK_BASIC_AUTH_USERS?Traefik basic auth users not set}"
```

**Restart Traefik:**
```bash
sudo docker compose restart traefik
```

### 8.3 Verify Let's Encrypt Certificates

Once Traefik is running, it should automatically obtain certificates for your domain(s).

```bash
# Check certificate file (should no longer be empty)
ls -lh ./traefik/acme.json

# View certificate details
sudo docker exec traefik cat /acme.json | jq .

# Monitor certificate generation in logs
sudo docker compose logs traefik | grep -i "certificate"
```

**Expected output:**
```
traefik  | time="..." level=info msg="Certificates obtained for domain..."
```

If this doesn't appear within 2 minutes, check:
- Router port forwarding (ports 80/443 are correctly forwarded)
- DuckDNS hostname is resolving: `nslookup <YOUR_DDNS_DOMAIN>`
- Your domain is accessible from the internet: `curl http://<YOUR_PUBLIC_IP>`

---

## Step 9: Service-Specific Setup

### 9.1 Traefik Dashboard

**Access URL:** `https://<YOUR_DDNS_DOMAIN>/dashboard/`

Credentials from Step 8.2

**Useful features:**
- View all routes and services
- Monitor certificate expiration
- Check middleware chain

### 9.2 AdGuard Home (DNS & Ad Blocking)

**Initial Setup (Local port - One-time only):**
1. Visit `http://<LOCAL_SERVER_IP>:<ADGUARD_SETUP_PORT>` (check docker-compose.yml for exact port)
2. Follow setup wizard:
   - Admin user: Create credentials
   - DNS address: Bind to `0.0.0.0` on port `53`
3. Save and complete

**After Setup:**
1. Access admin dashboard: `http://<LOCAL_SERVER_IP>:<ADGUARD_DASHBOARD_PORT>` (check docker-compose.yml)
2. Settings → Upstream DNS: Set to your preferred DNS providers (e.g., `1.1.1.1`, `8.8.8.8`)
3. Filters → Ad Blocking: Enable pre-loaded filter lists

**Configure Device DNS:**
- On each device (phone, laptop, TV, etc.), manually set DNS to `<LOCAL_SERVER_IP>`
- Set a fallback DNS provider (e.g., `8.8.8.8` or `1.1.1.1`)
- All DNS queries from that device will be filtered through AdGuard

### 9.3 Stremio Server (Media Streaming)

**Configuration:**
```bash
# Stremio server stores settings here
cat stremio-data/server-settings.json
```

**External Access:**
- Web UI: `https://<STREMIO_DOMAIN>/`
- Mobile/Desktop App: Add `https://<STREAMING_DOMAIN>:443` as external server

**Mobile Troubleshooting:**
- If codec errors: Switch player to `libVLC` in app settings
- Or use web app: `https://<STREMIO_DOMAIN>/` → "Add to Home Screen"

### 9.4 WireGuard (Remote VPN Access)

**Access Admin UI (Local only):**
`http://<LOCAL_SERVER_IP>:<WIREGUARD_UI_PORT>` (check docker-compose.yml)

**Generate Client Config:**
1. Click "New Client"
2. Scan QR code with phone VPN app (WireGuard, ProtonVPN, etc.)
3. Activate and test connectivity

**Connect Remotely:**
- From anywhere: Phone/Laptop connects via WireGuard
- Gets IP in range `10.8.0.x`
- Access all homelab services as if local

### 9.5 Jackett (Torrent Indexer)

**Access UI:** `http://gluetun:9117` (internally via Gluetun tunnel)

Or, if local:
```bash
# Forward Jackett port locally
ssh -L 9117:localhost:9117 user@<LOCAL_SERVER_IP>
# Then visit http://localhost:9117
```

**Configuration:**
1. Add indexer trackers (1337x, YTS, etc.)
2. API key: Shown on dashboard, add to Comet env

### 9.6 Comet (Media Addon)

**Access UI:** `https://<COMET_DOMAIN>/`

**Install in Stremio:**
1. Stremio Web UI → Addons
2. Search for "Comet" or enter URL: `https://<COMET_DOMAIN>/manifest.json`
3. Install and enable

### 9.7 Homepage (Local Dashboard)

**Access:** `http://<LOCAL_SERVER_IP>:<HOMEPAGE_PORT>` (check docker-compose.yml)

**Customize:**
```bash
# Edit bookmarks and services
nano ./homepage/config/bookmarks.yaml
nano ./homepage/config/services.yaml

# Restart
docker compose restart homepage
```

**Example services.yaml:**
```yaml
- AdGuard Home:
    icon: adguard.png
    href: http://<LOCAL_SERVER_IP>:<ADGUARD_DASHBOARD_PORT>

- Traefik Dashboard:
    icon: traefik.png
    href: https://<YOUR_DDNS_DOMAIN>/dashboard/

- Portainer:
    icon: docker.png
    href: http://<LOCAL_SERVER_IP>:<PORTAINER_PORT>
```

### 9.8 Portainer (Container Management)

**Access:** `http://<LOCAL_SERVER_IP>:<PORTAINER_PORT>` (check docker-compose.yml)

**First Login:**
1. Create admin user
2. Choose "local" or "remote" Docker environment
3. Browse containers, logs, and configs

### 9.9 Markets Dashboard (Portfolio & Global Indicators)

**Access:** `https://markets.<STREAMING_DOMAIN>` — basic auth, plus a LAN-only
allowlist like Fava.

A stdlib-only Python service built from `./markets` (no `pip`, no shell): it
serves `markets/static/` and `/api/dashboard` (with `/api/healthz` for probes),
pulling quotes and chart series from Onvista. Two tabs come from
`markets/instruments.json` — **Portfolio** (the index funds, by ISIN) and
**Markets** (indices, Brent, gold, FX, BTC) — each card showing its change for
the window selected in the header (`1W … MAX`). The browser refreshes every
5 minutes and when the tab becomes visible again.

- Reading the charts: every card plots Onvista's own series for that
  instrument, so the axis carries the real level (a fund's EUR NAV, the index
  points, USD per barrel) rather than a rebased percentage. Onvista's ranges are
  trailing windows — `M1` is four weeks, not a calendar month — and a series
  starts at the first tick *at or after* the cut-off, so the card's percentage
  is measured between the first and the last point of the line. The footer says
  which span that is (`5Y +21.90 % · since Aug 21, 2025`) and the hover title
  spells out both dates and the number of days covered. Three consequences are
  expected, not bugs: (1) the two iShares *S* share classes only launched on
  2025-08-21, so `world` and `em` have ~15 months of history and their `5Y`/
  `MAX` charts stop at the launch — the suffix names that date; (2) a fund NAV
  is published a day late, so the Portfolio cards trail the indices by a
  trading day (the `as of …` stamp shows it) and their `1W` window is Mon–Fri;
  (3) a window change can differ by 1–4 pp from the fund's published 1Y
  performance, because Onvista's `Y1` series begins on the first trading day
  *after* the anniversary and drops that gap's move (e.g. `nasdaq` `1Y +5.32 %`
  on the card vs `performance1YearPct` +9.11 %).

- When Onvista's chart endpoint is **closed** (see the two 429 shapes below), a
  card is drawn from the history this service records itself, backfilled with
  Onvista's dated prices: every successful quote poll appends one
  `[time, price]` sample per instrument to `/state/history/<id>.jsonl`, and once
  a day — on the startup prefetch and on the first dashboard load after the TTL
  — the service also fetches `performance_values?range=1Y` per instrument into
  `/state/history/<id>.anchors.json`. That second endpoint is the part of the
  history family that *still answers* (200 for every entity type, verified
  2026-12-07) and it returns one price at a handful of dated offsets: 1W/1M/3M/6M
  /52W/3Y/5Y/7Y/10Y, the last year-end, plus the dated 1W and 1M high/low. Ten
  requests a day therefore give `1M`, `3M`, `1Y` and `MAX` a real shape
  immediately instead of only the visits since the deploy, while `1W` gets its
  two extrema and the live quote. A card's `points_source` says which inputs it
  used — `upstream` (Onvista's series, which always wins when fresh), `local`
  (recorded samples only), `anchors` (backfill only, e.g. a fresh install),
  `local+anchors` (the normal state while the endpoint is closed) or `none` —
  and the chip reads `local history`, `anchors` or `local history + anchors`, so
  a self-recorded or backfilled line is never mistaken for Onvista's series.
  Samples win a shared instant over both. Samples are keyed by the
  quote's own timestamp, so a closed market cannot append the same instant
  twice. Its resolution follows your visits rather than a timer: a sample is
  only written when a quote is actually fetched, there is no background
  sampler, and the quote snapshot lives `max(MARKETS_QUOTE_TTL, Onvista's own
  max-age)` ≈ 50 min — so an open dashboard records about one point per 50 min
  and a week nobody looks at records nothing (`MARKETS_HISTORY_MIN_INTERVAL`,
  240 s, is only a throttle; the anchors are what cover that gap). The files are
  compacted once a day (7 days at full
  resolution, hourly up to 120 days, daily beyond — ~5k samples per instrument
  per year). Recording is best-effort by design: an unwritable directory turns
  it off (`history.writable=false`) instead of failing the service, and the
  charts then fall back to whatever the upstream still answers;
  `MARKETS_ANCHORS_ENABLED=0` turns only the backfill off and
  `MARKETS_ANCHOR_TTL` (86400 s) sets its cadence.
- Nothing to configure: `MARKETS_DOMAIN` is optional with the nested default
  `markets.${STREAMING_DOMAIN}`, so the hostname is labels-only — no `.env`
  entry, no DuckDNS record and no published port. AdGuard's
  `*.<STREAMING_DOMAIN>` rewrite and the existing `letsencrypt` resolver are
  enough. `MARKETS_STATE_DIR` is optional the same way (default
  `/mnt/disk1/markets`).
- One directory on disk, and it is not the repo: the recorded history lives in
  `${MARKETS_STATE_DIR:-/mnt/disk1/markets}` (bind-mounted at `/state`, on the
  data drive next to Immich's uploads) because it has to survive a restart —
  the upstream *responses* stay in the tmpfs
  (`MARKETS_CACHE_DIR=/tmp/markets-cache`) since the root filesystem is
  read-only. Create it once, as the uid the container runs as:
  `sudo install -d -o 10001 -g 10001 -m 750 /mnt/disk1/markets`
  (`./scripts/start-homelab.sh` warns if it is missing or owned by someone else, and
  `docker compose … up` would otherwise leave a root-owned directory behind).
- Backing off is deliberate, for the same reason Onvista throttles per IP: an
  HTTP 429 pauses **only** the throttled endpoint for at least 15 min (doubling
  on repeats, `Retry-After` honoured as a floor, ~10 % jitter so nothing probes
  in lockstep), an HTTP 403 pauses **everything** for an hour (that status means
  the client is refused, not that one endpoint is busy), request starts stay 4×
  wider apart for 10 min after a cooldown expires, and a response's
  `Cache-Control: max-age` raises that scope's TTL (up to 30 min) so bytes
  Onvista already calls fresh are not re-fetched. Nothing is retried into a
  named wait: a 5xx that carries `Retry-After` stops the endpoint just like a
  429. Knobs: `MARKETS_RATE_LIMIT_*`, `MARKETS_FORBIDDEN_*`,
  `MARKETS_UPSTREAM_MAX_AGE_CAP`, `MARKETS_UPSTREAM_MIN_INTERVAL`,
  `MARKETS_UPSTREAM_WORKERS` and `MARKETS_TRANSIENT_BACKOFF`, all listed by
  `python markets/server.py --help`.
- Not every 429 is a quota, and the two shapes need different answers (checked
  2026-12-06). A **refused request** comes from Onvista's edge: `quote` answered
  `429` for a `Python-urllib`/curl `User-Agent` and `200` for a browser one from
  the same IP in the same second, so the fix is the request shape (the client
  sends a Chrome UA + `Referer`, and `Referer` turns out not to matter). A
  **closed endpoint** answers every caller with the app-shaped
  `429 {"errorMessage":"Too many requests","statusCode":429,"errorCode":1500}`
  body: on 2026-12-04 `simple_chart_history` — and `chart_history`/
  `eod_history` — went that way for anonymous clients, and on 2026-12-06 it was
  still closed for every range, with and without `Referer`/`X-ov-token`/
  cookies, over HTTP/2 and HTTP/1.1, from three independent networks (this host,
  the editor's fetch tool, `r.jina.ai`), while `quote`/`quotes`/
  `performance_values`/`times_and_sales` answered `200` and every price card kept
  updating. Nothing local clears that: not waiting, not a restart (it only drops
  the tmpfs chart cache) and not a different egress IP — routing the fetches
  through Gluetun would collect the same 429 from another address, because it is
  the endpoint that is closed, not a per-IP bucket. The charts therefore stop
  being empty because of this service: they are drawn from the samples it records
  itself (see the recording bullet above), and only the *backfill* — anything
  older than the first recorded sample — is missing until Onvista reopens the
  endpoint or the series source changes. What the back-off buys is
  cheapness: 900 s doubling to 4 h is a few probes a day instead of a fan-out
  every 5 minutes, and `rate_limited_blocks` in `/api/dashboard` lets the banner
  say "rate-limiting … next attempt in about N min" for a single 429 but
  "closed rather than busy — cannot be cleared from this dashboard" from three
  on, so a dead upstream stops looking like a local fault.
- Listed on the Homepage dashboard next to Fava (`homepage/config/services.yaml`
  — git-crypt protected, so edit only with the repo unlocked, then
  `docker restart homepage`: link edits are not picked up otherwise). It is a
  plain link plus the `markets` container, exactly like the other tiles.
- Deploying/updating: `./scripts/start-homelab.sh` builds it during `up`, so the first
  start needs no separate build step — but `up` only builds when the image is
  missing, so **after editing `markets/` you must rebuild explicitly**. A bare
  `sudo docker compose build markets` fails with
  `no configuration file provided: not found` — the repo has **no** root
  `compose.yaml`, the stack is only the 9 split files merged in order. Either use
  the script, or repeat the `-f` list by hand:
  `sudo docker compose -f docker-compose.base.yml -f docker-compose.proxy.yml -f docker-compose.vpn.yml -f docker-compose.media.yml -f docker-compose.home.yml -f docker-compose.services.yml -f docker-compose.immich.yml -f docker-compose.nextcloud.yml -f docker-compose.homeassistant.yml build markets`
  (then `… up -d markets`, or `… up -d --build markets` in one go), and finish
  with `bash tests/status/test_markets.sh`.
- No request bodies: the handler never reads one, so anything carrying
  `Content-Length`/`Transfer-Encoding` is answered with `Connection: close`
  instead of leaving the bytes on the keep-alive socket (`_drop_body()`;
  keep-alive request desync, `SECURITY.md` M1, pinned by the raw-socket checks in
  the offline suite).
- Troubleshooting: `curl -u <user>:<pass> https://markets.<STREAMING_DOMAIN>/api/healthz`
  reports `ok`/`degraded`, the age of the quote cache, and the state of each
  range's series cache. `degraded` means Onvista answered badly within the last
  15 minutes; the UI keeps showing the cached values ("stale") instead of
  failing. `upstream.scopes.{quotes,series}` carries each endpoint's status,
  cooldown and `consecutive_blocks`, `upstream.host` the 403 gate and
  `upstream.cache_max_age` the TTL floor in force: `series` paused with a high
  block count while `quotes` shows `errors: 0` is the signature of an endpoint
  Onvista shut to anonymous callers, not of anything this stack can fix. The
  `history` block is the recording's own state: `writable: false` means
  `${MARKETS_STATE_DIR}` is missing or not owned by uid 10001 (fix the directory,
  then restart the container), `samples`/`instruments` how much is on disk and
  `stored_since` the oldest sample — a `1y`/`max` chart cannot show more than
  from that date.
- Offline checks: `python3 markets/tests/test_server.py` exercises the parsers,
  the downsample/cache logic and the HTTP handler (404/405/400, security
  headers) against fake fetch functions — no network and no Docker needed. It is
  excluded from the image; the deployed cost is covered by
  `tests/status/test_markets.sh`.

### 9.10 Home Assistant (Home Automation)

- Nothing to configure: the service is defined in
  `docker-compose.homeassistant.yml` with labels only. The hostname is
  `homeassistant.${STREAMING_DOMAIN}` — `HOMEASSISTANT_DOMAIN` is an optional
  override with a nested default, so no `.env` entry is needed (AdGuard already
  rewrites `*.<STREAMING_DOMAIN>` to this host and the existing `letsencrypt`
  resolver issues the certificate).
- State lives **outside the repo**: `${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}`
  → `/config`. Set `HOMEASSISTANT_CONFIG_DIR` in `.env` to move it; the path must
  be absolute, **owned by root** and already exist on a mounted drive
  (`sudo mkdir -p /mnt/disk1/homeassistant && sudo chown -R 0:0 /mnt/disk1/homeassistant`),
  which `./scripts/start-homelab.sh` preflights — it refuses to start otherwise, so an
  unmounted drive cannot make Docker create the directory on the root
  filesystem. The owner matters: the container has `cap_drop: ALL` (no
  `CAP_DAC_OVERRIDE`), so a directory created as a plain user makes HA abort with
  `PermissionError: [Errno 13] Permission denied: '/config/.ha_run.lock'` and
  restart-loop. Do not point it into the checkout — the container runs as root,
  so an in-repo directory becomes root-owned (the AdGuard problem) and would put
  HA's auth store and database on a git path that git-crypt does not cover.
- **`http:` YAML is dead as of 2026.11**, and this deployment does not rely on it.
  HA imports the YAML block **once** into `/config/.storage/http` and then obeys
  only that store; a config staged there is a five-minute *trial* that
  auto-reverts (and restarts HA) unless it is promoted in
  Settings → System → Network. `./scripts/start-homelab.sh` therefore owns the store in
  its preflight: it promotes a pending trial if there is one, otherwise adds
  `use_x_forwarded_for: true` + `trusted_proxies: [172.16.0.0/12]` to the
  **stable** slot (stopping the container first — HA would otherwise rewrite the
  file from memory). That block is mandatory, not cosmetic: Traefik always sends
  `X-Forwarded-For`, and without it HA answers **every** proxied request with
  `400: Bad Request` (the router, `/api/` and the WebSocket all break; the log
  says *"not set-up for reverse proxies"*). With it HA also logs the real client
  address instead of Traefik's bridge address. Change those values later through
  Settings → System → Network, not in `configuration.yaml` — an `http:` block
  there only produces a `yaml_still_present_after_migration` repair.
- First boot: open `https://homeassistant.<STREAMING_DOMAIN>` (LAN or WireGuard
  only — a WAN client gets `403` from the allowlist), create the owner account,
  then pair the companion apps. There is no Traefik basic auth **on purpose**: the
  iOS/Android apps cannot answer a basic-auth challenge, so `auth` would break
  them while the browser kept working.
- The image is **pinned** (`2026.12.2`, the release `stable` resolved to on
  2026-12-11 — bumped from `2026.11.3` for the `orjson` security advisory)
  because HA ships breaking changes every month and cannot be downgraded: bump it
  deliberately, read the release notes, then `./scripts/start-homelab.sh` (a new
  `-f` file means the generated `docker-compose.full.yml` has to be regenerated
  too — the script does that).
- Hardening: `cap_drop: ALL` + `NET_RAW` only, `no-new-privileges`,
  memory `1G`, no published port, not privileged and not `network_mode: host`.
  Do **not** add `init: true`: the image is s6-overlay based and its PID-1 shim
  aborts with `s6-overlay-suexec: fatal: can only run as pid 1` (exit `100`,
  restart loop) as soon as docker-init owns PID 1 — the first deploy hit exactly
  that; s6 supervises what it starts. A Zigbee/Z-Wave USB stick is the only
  expected change (`devices:` + `group_add: "20"`), and it must be uncommented
  in the compose file.
- Known limits: `sec-headers` disables geolocation/microphone (browser Assist
  voice input will not work) and forbids iframes, and `ratelimit-gui` — not the
  shared `ratelimit` — is required so the cold frontend burst and the
  `/api/websocket` upgrade are not answered `429`.
- Verify with `bash tests/status/test_homeassistant.sh` (container health, no
  published ports, hardening, router `200`, `/api/` `401` without a
  `WWW-Authenticate` challenge, WebSocket `101`, state outside the repo, TLS).

### 9.11 Personal Site (Portfolio & Contact Form)

Two containers built from `./personal-site` (the standalone Astro project, copied
in as-is — its own `README.md` and `docker-compose.yml` describe the same pair and
are **not** used by this stack):

| Service | What it is | Where |
|---------|------------|-------|
| `personal-site-web` | Astro static build served by Caddy on `:8080`, proxies `/api/*` to the contact API | `proxy_network` + `personal-site-net` |
| `personal-site-contact` | Express + Zod + nodemailer contact form on `:3000` | `personal-site-net` only |

- **Access:** `https://user.example.duckdns.org` (the `PERSONAL_SITE_DOMAIN`
  default, i.e. `user.<STREAMING_DOMAIN>`). This is the only service in the stack
  that is deliberately **public**: no `auth`, no IP allowlist — the routers chain is
  `crowdsec,ratelimit` only. It lives under `STREAMING_DOMAIN` so AdGuard's
  `*.<STREAMING_DOMAIN>` rewrite reaches it from the LAN while DuckDNS covers the WAN.
- **No `sec-headers`:** the `Caddyfile` already sends HSTS, `X-Frame-Options: DENY`,
  `Referrer-Policy: strict-origin-when-cross-origin` and a `Permissions-Policy`; the
  shared middleware would loosen them. `tests/status/test_personal_site.sh` pins them.
- **Alternate hostname (optional):** `PERSONAL_SITE_ALT_DOMAIN` adds a second name to
  the *same* router (`Host(primary) || Host(alt)`), so both answer with the same
  middlewares and a certificate from the same resolver — e.g. a free `*.is-a.dev`
  subdomain (register it with a PR that adds `domains/<name>.json` to `is-a-dev/register`)
  whose `CNAME` points at the DuckDNS name. Leave it unset until that name resolves to
  this host: Traefik requests a certificate for every host in the rule, and a name Let's
  Encrypt cannot validate only collects failed validations (five per hostname per hour).
  Canonical/OG/sitemap/RSS stay on `PERSONAL_SITE_URL`, so the alternate name is "also
  reachable at" — making it the canonical origin means changing `PERSONAL_SITE_URL` and
  rebuilding. From the LAN such a name is not covered by AdGuard's
  `*.<STREAMING_DOMAIN>` rewrite, so it hairpins through the WAN unless an exact
  rewrite for it is added there. `./scripts/start-homelab.sh` warns when its public `A`
  record disagrees with the primary's.
- **`.env` knobs** (`PERSONAL_SITE_*`): `PERSONAL_SITE_DOMAIN`, `PERSONAL_SITE_URL`,
  `PERSONAL_SITE_SMTP_{HOST,PORT,SECURE,USER,PASS}`, `PERSONAL_SITE_MAIL_{TO,FROM}`,
  `PERSONAL_SITE_MAIL_SUBJECT_PREFIX`, `PERSONAL_SITE_DRY_RUN` and
  `PERSONAL_SITE_REQUIRE_SMTP` (the container sees them as `DRY_RUN`/`REQUIRE_SMTP`,
  the names the standalone project uses). While `PERSONAL_SITE_SMTP_HOST` is empty the
  API is in **dry-run** (nodemailer `jsonTransport`: the submission is logged, nothing is
  sent); set `PERSONAL_SITE_REQUIRE_SMTP=true` once real credentials exist so a typo fails
  at startup instead of silently dropping mail.
- **Turning delivery on** — one command, or by hand.

  ```bash
  ./scripts/set-personal-site-smtp.sh --provider gmail --user you@gmail.com \
    --from 'Your Name <you@gmail.com>' --require-smtp --test
  ```

  That prompts for the app password, writes the `PERSONAL_SITE_*` keys (mode 600, atomic), forces
  `PERSONAL_SITE_DRY_RUN=false`, recreates **only** `personal-site-contact` and reads the container's
  startup line back (`--dry-run` prints the plan; `--pass-stdin` is the non-interactive form; `--provider`
  also knows `fastmail`, `brevo`, `smtp2go` and `custom`). By hand it is
  ([full recipe with the per-provider table and the log signatures](personal-site/README.md#delivering-the-form-by-email-smtp)):
  an **app password** from the mail provider, the five `PERSONAL_SITE_SMTP_*` values in `.env`,
  `PERSONAL_SITE_DRY_RUN=false` (**`env.example` ships `true`**, and `DRY_RUN=true` forces dry-run
  even with perfect credentials — the most common "it validates but nothing is sent"),
  `PERSONAL_SITE_MAIL_FROM` set to an address that account may really send as (Gmail answers
  `553`/`550` for a sender it does not own, e.g. `no-reply@<own domain>`), then `./scripts/start-homelab.sh`
  (a restart would not do: the transport is built at startup). `docker logs personal-site-contact | head -3`
  must show `listening on :3000 (production)` *without* `, dry run` before a test submission means anything.
- **`SITE_URL` is a build arg** — it feeds canonical/OG URLs, the sitemap and the RSS
  feed, so changing it needs a **rebuild**, not a restart. `./scripts/start-homelab.sh` warns
  when `PERSONAL_SITE_URL` and the router hostname disagree.
- **Build/rebuild** (a code change is not picked up by `up`, which only builds when the
  image is missing):

  ```bash
  sudo docker compose -f docker-compose.base.yml -f docker-compose.proxy.yml \
    -f docker-compose.vpn.yml -f docker-compose.media.yml -f docker-compose.home.yml \
    -f docker-compose.services.yml -f docker-compose.immich.yml \
    -f docker-compose.nextcloud.yml -f docker-compose.homeassistant.yml \
    build personal-site-web personal-site-contact
  ./scripts/start-homelab.sh
  ```

  A stale image is the usual reason a committed edit is invisible in the browser: nothing here rebuilds
  on `up`, so `sudo docker images --format '{{.Repository}} {{.CreatedAt}}' | grep personal-site` must
  show a build time newer than the commit you are looking at.
- **Dependency advisories** are not a build-log decoration. Both Dockerfiles install quietly
  (`npm ci --no-audit --no-fund` plus `NPM_CONFIG_UPDATE_NOTIFIER=false`, so no funding line, no npm
  release notice and no advisory summary), and the check is a deliberate step run in the same image —
  the host has no Node: `npm run audit` / `npm run audit:fix` from `personal-site/`, per
  [Dependency installs and advisories](personal-site/README.md#dependency-installs-and-advisories).
  `npm audit fix --force` is never the answer (it jumps majors, and an `astro`/`vite` major is not a
  patch); a build proves the tree is clean with `--build-arg AUDIT=1`, off by default so a fresh
  advisory cannot break `./scripts/start-homelab.sh`.
- **Hardening:** both containers are `read_only` (only `/tmp` is writable),
  `cap_drop: ALL`, `no-new-privileges`, `deploy.resources.limits.memory`
  `256M`/`192M`, run as `caddy` (uid 10001) and `node`, and publish no ports. The
  contact API is on `personal-site-net` alone, so it needs SMTP egress but cannot
  reach Traefik, the admin UIs or any backend.
- **Rate limiting:** Traefik's shared bucket on the router, plus the API's own
  `5 requests / 10 min per IP` (it trusts the private-range proxy chain, so the real
  visitor address is the one counted). A `429` from the form after a few rapid submits is
  this limiter, not a fault.
- **Content** lives in `personal-site/src/config/site.ts` and
  `personal-site/src/content/{blog,projects}/*.mdx` (frontmatter is validated by
  `src/content.config.ts`). Conventions that are easy to undo: the email address is *printed* only on
  `/contact` — the hero, header, footer and `/about` link there instead, and the social row carries a
  mail *icon*, not the text — there is no RSS icon anywhere, while `/rss.xml` is still built, still
  advertised with `<link rel="alternate">` and still asserted by the status test, so remove the icon,
  never the route, and `/projects` splits by the `kind` frontmatter field into employer/client work and
  personal projects (the homelab is `kind: personal`, so it never reads as professional experience).
  The CV is not a download either: `/about` links `/contact?topic=cv`, and `ContactForm` prefills the
  subject and message from `site.contactTopics`, so the PDF is sent by reply (the homepage hero's second
  button is "More about me" → `/about`, not `/blog`).
  The hero card and the `/about` rail are the same component (`ProfileCard.astro`), which is what keeps
  the two boxes identical. The writing archive is a placeholder for now (`site.writing.published:
  false`): `/blog` and the homepage section render `WritingNote.astro` instead of a list, the post
  pages are not generated and `/rss.xml` stays valid with no items, while the four MDX posts sit
  untouched in `src/content/blog/` — flipping that one flag brings everything back. The favicon's
  PNG/ICO set (`favicon.ico`, `favicon-32.png`, `icon-192/512.png`, `apple-touch-icon.png`,
  `maskable-512.png`) is generated from `public/favicon.svg` by `tools/make-icons.py`; the SVG alone
  leaves Safari and iOS without an icon.
- **Verify** with `bash tests/status/test_personal_site.sh` (containers, users, no published
  ports, network placement, hardening, router `200` without a `WWW-Authenticate`,
  Caddy headers, `/healthz`, `robots.txt`, `rss.xml`, canonical URL, the CV-request link plus the
  form's prefill payload, `404` status,
  `/_astro/*` cache headers, contact POST probes, TLS).

---

## Step 10: Accessing Services

### From Home Network (Local)
```bash
# AdGuard DNS Dashboard
http://<LOCAL_SERVER_IP>:<ADGUARD_DASHBOARD_PORT>

# Traefik Dashboard (requires basic auth)
https://<LOCAL_SERVER_IP>/dashboard/

# Stremio Web UI
https://<LOCAL_SERVER_IP>/

# Homepage Dashboard
http://<LOCAL_SERVER_IP>:<HOMEPAGE_PORT>
```

### From Internet (Remote)
```bash
# All services via DuckDNS domain with HTTPS
https://<YOUR_DDNS_DOMAIN>/dashboard/       # Traefik
https://<STREMIO_DOMAIN>/                 # Stremio
https://<COMET_DOMAIN>/                   # Comet

# Mobile Stremio App
Add external server: https://<STREAMING_DOMAIN>:443
```

### Via WireGuard VPN
```bash
# Connect WireGuard tunnel from any device
# Then access internal IPs as if local:
http://<LOCAL_SERVER_IP>:<ADGUARD_DASHBOARD_PORT>   # AdGuard
http://<LOCAL_SERVER_IP>:<PORTAINER_PORT>           # Portainer
http://gluetun:9117                                 # Jackett (if in gluetun network)
```

---

## Repository Layout & Host Utilities

The root of the checkout is the Compose project: the nine `docker-compose.*.yml`
files, `env.example`, the generated (gitignored) `docker-compose.full.yml`, the
service build contexts and the documentation. **Anything executable lives in a
directory of its own**, so a new script has an obvious home:

| Path | What lives there |
|------|------------------|
| `scripts/` | host-side entrypoints and maintenance utilities (table below) |
| `scripts/lib/compose.sh` | the single list of the nine compose files, plus `homelab_env_value`/`homelab_env_address` — a sourced library, **not** a program |
| `audit/` | exposure/DNS/firewall/CVE checks and their helpers |
| `tests/status/` | the post-deploy service status suite |
| `price-fetcher/`, `markets/`, `personal-site/` | the three services built from source (each carries its own offline test) |

Every script resolves the checkout from its own location
(`REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"`) and `cd`s there
before doing anything, so all of them run from **any** working directory — and
`sudo ./scripts/…` works from anywhere too. Each one takes `--help`.

| Command | What it does | Needs |
|---------|--------------|-------|
| `./scripts/start-homelab.sh [--no-pull] [--no-prune]` | preflights secrets/modes/mounts (including Home Assistant's reverse-proxy trust and the baobab scan anchor), pulls, `up -d --remove-orphans` over the nine files, prunes dangling images, regenerates `docker-compose.full.yml` | unlocked `.env`, Docker access (`sudo` unless you are in the `docker` group) |
| `./scripts/stop-homelab.sh` | `down --remove-orphans` over the same nine files in the same order — volumes and data are kept | unlocked `.env`, Docker access |
| `./scripts/upgrade-nextcloud.sh [TARGET_MAJOR]` | Nextcloud major upgrade one hop at a time (default `35`), waiting for each `occ upgrade` to finish | unlocked `.env`, sudo |
| `./scripts/set-traefik-password.sh [-u NAME] [--password-stdin]` | rotates the shared HTTP basic-auth password (bcrypt cost 10) behind the `auth` middleware, rewrites `TRAEFIK_BASIC_AUTH_USERS` in `.env`, recreates `traefik`, then probes the result; also `--dry-run`, `--no-recreate` | `python3` + `bcrypt` or `htpasswd`, sudo for the recreate |
| `./scripts/set-personal-site-smtp.sh --provider gmail --user you@example.com` | turns the contact form's dry-run into real email: provider presets (`gmail`/`fastmail`/`brevo`/`smtp2go`/`custom`), app-password prompt (never echoed), atomic `.env` rewrite at mode 600 with `PERSONAL_SITE_DRY_RUN=false`, recreate of `personal-site-contact` **only**, then the container's own startup line is read back; `--require-smtp`, `--from`, `--to`, `--pass-stdin`, `--test`, `--dry-run`, `--no-recreate` | `python3`, sudo for the recreate |
| `./scripts/prune-stale-acme-certs.sh [--apply]` | removes only **expired** certificates from `traefik/acme.json` (dry-run by default; backups go outside the repo) | sudo + docker for `--apply` |
| `./scripts/firewall-docker-user.sh [--dry-run\|--status\|--install-system]` | the DOCKER-USER chains plus the UFW INPUT half that Docker → host traffic needs; `--install-system` deploys the root-owned copy and its systemd unit | root (except `--dry-run`/`--help`) |
| `bash tests/status/run_all.sh [--service NAME] [-v\|--verbose]` | per-service health, router, TLS and WebSocket checks | live stack |
| `./audit/run-all.sh [--track …]` | exposure, DNS, firewall and config-hygiene audits | live host |
| `./audit/scan-vulnerabilities.sh [--update] [-s trivy\|grype]` | CVE scan of every image, writes `vulnerabilities-report.txt` | docker |
| `sh price-fetcher/fetch-prices.sh` | the NAV fetch loop — runs **inside** `price-fetcher`, not by hand; its `PRICES_*` knobs exist for its test | — |

To drive Compose directly (merge validation, logs, one-off commands), source the
library instead of repeating nine `-f` flags:

```bash
source scripts/lib/compose.sh
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" config -q      # merge check
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" logs -f traefik
```

`scripts/lib/compose.sh` refuses to be executed — `bash scripts/lib/compose.sh`
prints how to source it and exits 2, so a bare run cannot look like a successful
check.

---

## Testing

The `tests/status/` directory contains a comprehensive service test suite that verifies every service is running, reachable, and correctly configured.

### Quick Start

```bash
# On the homelab host itself
bash tests/status/run_all.sh

# From a laptop on the same network (network-only mode)
HOMELAB_HOST=192.168.1.100 bash tests/status/run_all.sh

# With verbose output
bash tests/status/run_all.sh --verbose

# Run a single service's tests
bash tests/status/run_all.sh --service crowdsec
bash tests/status/run_all.sh --service fava
```

### Remote Mode

When running from a machine that isn't the homelab host (e.g., a development laptop on the same LAN), set `HOMELAB_HOST`:

```bash
HOMELAB_HOST=192.168.1.100 bash tests/status/run_all.sh
```

In remote mode:

| Check type | Behavior |
|------------|----------|
| **Docker container checks** | Skipped (`docker exec` not available remotely) |
| **File system checks** | Skipped (config files on homelab host) |
| **HTTP/HTTPS checks** | Run against `HOMELAB_HOST` |
| **DNS checks** | Run against `HOMELAB_HOST` (AdGuard) |
| **Port checks** | Run against `HOMELAB_HOST` |

**For full test coverage**, run on the homelab host or via SSH:

```bash
# SSH mode (requires key-based auth)
HOMELAB_HOST=192.168.1.100 HOMELAB_SSH_USER=user bash tests/status/run_all.sh

# Or install the test suite on the homelab host and run directly
```

**Important:** Without a decrypted `.env` file, TLS certificate checks and domain-name-based tests will be skipped. Decrypt `.env` first:

```bash
git-crypt unlock  # Requires your git-crypt key
```

### What Gets Tested

| Test | Checks |
|------|--------|
| **Socket Proxy** | Container running, permissions restricted, internal-only network |
| **Traefik** | Dashboard reachable, HTTP→HTTPS redirect, TLS certs (Let's Encrypt), security headers, rate limiting, middleware chain |
| **CrowdSec** | LAPI reachable, collections loaded, scenarios active, **attack simulation** (SQLi, path traversal, Log4j, ThinkPHP CVE, bad user-agents) |
| **DuckDNS** | Recent IP update logged, DNS resolution matches public IP |
| **WireGuard** | UDP tunnel up, admin UI protected, client config present, VPN subnet configured |
| **Gluetun** | OpenVPN running, **VPN IP masking verified** (container IP ≠ host IP), **DNS leak check**, kill switch firewall rules, published ports accessible |
| **Stremio** | Web UI + streaming API reachable, CORS headers, **GPU passthrough & VA-API hardware transcoding verification**, ffmpeg codecs |
| **FlareSolverr** | Runs through VPN, health endpoint responds, internet connectivity |
| **Jackett** | Dashboard + API reachable, runs through VPN, indexers configured, VPN internet connectivity |
| **Comet** | Manifest valid, catalog endpoint works, Jackett connectivity |
| **Komga** | API reachable, libraries configured, books directory populated |
| **AdGuard Home** | DNS resolution (UDP + TCP), **ad blocking verification** (real ad domains blocked, legitimate domains pass), admin dashboard, setup wizard exposure check |
| **Homepage** | Dashboard reachable, **no public Traefik exposure**, config files present, Docker integration |
| **Portainer** | Web UI reachable, **no public Traefik exposure**, Docker socket mounted, data directory present |
| **Doku** | Web UI reachable, **no public Traefik exposure**, Docker socket + data mounted read-only |
| **Fava** | **Unauthorized access blocked (401)**, IP allowlist verified (4 ranges), **full middleware chain audit** (fava-local-only, auth, sec-headers, crowdsec), TLS cert, bean files present |
| **Price Fetcher** | Prices file updated within 25h, correct file ownership, valid Beancount format, expected fund tickers present |
| **Markets** | **Unauthorized access blocked (401)** at the router and `/api/*`, read-only rootfs + `cap_drop: ALL` + `no-new-privileges`, tmpfs-only cache, `/api/healthz` window map, unknown range answered `400`, Chart.js bundle served |
| **Home Assistant** | Container healthy, **no published ports**, hardening (`cap_drop: ALL` + `NET_RAW`, `no-new-privileges`, not privileged, memory limit), **no `docker-init` and PID 1 is the image's own s6 `/init`**, router redirects/reachable, `/manifest.json` answered, `/api/` answered `401` **without** a basic-auth challenge, **`use_x_forwarded_for` + `trusted_proxies` in the stable slot of `.storage/http`** (a proxied request is answered `400` without it), WebSocket `/api/websocket` answered `101` over `--http1.1` (the `ratelimit-gui` proof), state directory outside the repo and root-owned, `configuration.yaml` present, TLS cert |

### Security-Focused Tests

Several tests go beyond basic reachability:

- **CrowdSec** sends actual attack payloads (SQL injection, path traversal, Log4j CVE, ThinkPHP CVE, scanner user-agents) and verifies CrowdSec detects them within 30 seconds
- **Gluetun** compares the host's real public IP against the IP visible inside the VPN container — if they match, the VPN is leaking
- **AdGuard** queries real ad/tracker domains and verifies they resolve to `0.0.0.0` while legitimate domains resolve normally
- **Fava** verifies all four security layers are active and the IP allowlist contains all expected ranges
- **LAN-only services** (Homepage, Portainer, Doku) are checked for the absence of Traefik labels — ensuring they aren't accidentally exposed to the internet

### Test Status

All tests are **read-only** — they inspect and query but never modify configuration or data. Safe to run on a live production homelab.

---

## Troubleshooting

### Traefik Won't Start
```bash
# Check logs
sudo docker compose logs traefik | tail -50

# Common issues:
# 1. acme.json permissions wrong
sudo chmod 600 ./traefik/acme.json
sudo chown $USER:$USER ./traefik/acme.json

# 2. Port 80/443 in use
sudo lsof -i :80,443

# 3. Let's Encrypt rate limit
# Wait 1 week or request new domain
```

### Port Forwarding Not Working
```bash
# Verify ports are accessible from internet
curl http://YOUR_PUBLIC_IP:80
curl http://YOUR_PUBLIC_IP:443

# Check if port forwarding is set in router
# Test from external network (phone on mobile data)

# Check firewall on host
sudo ufw status

# Verify DHCP reservation
ip route show
```

### Let's Encrypt Certificate Not Generating
```bash
# Check Traefik logs
sudo docker compose logs traefik | grep -i "challenge\|acme\|certificate"

# Verify DuckDNS is resolving
nslookup <YOUR_DDNS_DOMAIN>
# Should return your public IP

# Check acme.json file
sudo cat ./traefik/acme.json | jq .
```

### AdGuard DNS Not Blocking Ads
```bash
# Verify container is running
sudo docker compose ps | grep adguardhome

# Check device DNS settings
# Each device should be manually configured to use <LOCAL_SERVER_IP> for DNS

# On client device, verify DNS:
# Windows: ipconfig /all | find "DNS"
# Linux: cat /etc/resolv.conf
# Mac: networksetup -getdnsservers en0

# If not using AdGuard's DNS, devices won't see ads blocked
```

### Stremio Mobile App Connection Issues
```bash
# Verify external domain is working
curl -k https://<STREAMING_DOMAIN>

# Check Stremio logs
sudo docker compose logs stremio | tail -30

# Mobile app expects HTTPS on port 443
# Ensure port forwarding is correct
```

### GlueTun Not Connecting to VPN
```bash
# Check logs
sudo docker compose logs gluetun | tail -50

# Common issues:
# 1. Wrong VPN credentials
# Verify OPENVPN_USER and OPENVPN_PASSWORD in .env

# 2. VPN provider changed format
# Re-download .ovpn file from provider

# 3. OpenVPN server down
# Try different OpenVPN server/location

# Test if VPN is working
docker exec gluetun curl ifconfig.me
# Should return VPN provider's IP, not your home IP
```

### Container Port Conflicts
```bash
# Find what's using a port
sudo lsof -i :51820
sudo fuser -n tcp 51820

# Kill conflicting process (optional)
sudo kill -9 <PID>

# Or change port in docker-compose.yml
```

### High Memory Usage
```bash
# Check memory per container
sudo docker stats

# Limit memory in docker-compose.yml
services:
  stremio:
    deploy:
      resources:
        limits:
          memory: 4G  # Stremio can be memory-hungry
```

### Permission Denied Errors
```bash
# Most issues stem from non-sudo access
# Either run with sudo, or:

# Add current user to docker group
sudo usermod -aG docker $USER

# Re-login or run:
newgrp docker

# Then retry without sudo
docker compose ps
```

---

## Security & Vulnerability Management

This repo includes a full security posture documented in three files:

| File | Purpose |
|------|---------|
| [`SECURITY.md`](SECURITY.md) | Living security report — findings, mitigations, and scorecard (25 tracked items) |
| [`docs/archive/SECURITY_AUDIT.md`](docs/archive/SECURITY_AUDIT.md) | Point-in-time audit (2026-10-19): service exposure, auth, remediation plan |
| [`docs/SECURITY_CVE_TRACKER.md`](docs/SECURITY_CVE_TRACKER.md) | CVE register + scan history + remediation workflow |

Historical/one-off reports (not maintained) live in [`docs/archive/`](docs/README.md): `AUDIT_REPORT.md`, `VPN_PRIVACY_AUDIT.md`.

### Vulnerability Scanning

Run a periodic CVE scan of all container images (Trivy by default, Grype supported):

```bash
# First run (updates Trivy DB)
./audit/scan-vulnerabilities.sh --update

# Subsequent runs
./audit/scan-vulnerabilities.sh

# Use Grype instead
./audit/scan-vulnerabilities.sh -s grype
```

The scan writes `vulnerabilities-report.txt` and you should append new HIGH/CRITICAL findings to `docs/SECURITY_CVE_TRACKER.md` per the remediation workflow there.

### Recommended cron

Weekly scan (e.g., Sunday 02:00):

```cron
0 2 * * 0 cd /home/<user>/Documents/homelab && ./audit/scan-vulnerabilities.sh >> /var/log/scan-vulnerabilities.log 2>&1
```

### Authentication Posture (as of 2026-07-25)

All Traefik-exposed routers now enforce the centralized middleware chain `crowdsec,ratelimit,sec-headers,auth`:

| Router | Service | Auth |
|--------|---------|------|
| `api` | Traefik Dashboard | Basic Auth |
| `whoami` | Test service | Basic Auth |
| `stremio-web` | Stremio Web UI | Basic Auth |
| `stremio-api` | Stremio Streaming API | Basic Auth |
| `comet` | Comet addon | Basic Auth |
| `fava` | Beancount/Fava | Basic Auth + IP Allowlist |
| `markets` | Portfolio & Markets dashboard | Basic Auth + IP Allowlist |
| `personal-site` | Portfolio + contact form (public by design) | None — CrowdSec + rate limit |

> ⚠️ **Remaining open items:** gluetun host ports (9117/11470/8080), AdGuard 3001, wg-easy 51821, Traefik dashboard IP allowlist, `forwardedheaders.trustedips` scope. See `docs/archive/SECURITY_AUDIT.md §5`.

---

## Migrating to a New Server

To move this entire stack to a different machine:

### 1. Backup Current Setup

```bash
# On old server
cd ~/homelab

# Backup all data
tar -czf homelab-backup-$(date +%Y%m%d).tar.gz \
  .env \
  windscribe.ovpn \
  traefik/acme.json \
  adguard/conf \
  adguard/work \
  homepage/config \
  stremio-data/ \
  crowdsec/config \
  crowdsec/data \
  wireguard/

# Transfer backup to new server
scp homelab-backup-*.tar.gz user@new-server:/tmp/
```

### 2. Prepare New Server

```bash
# On new server
sudo apt update && sudo apt upgrade -y
sudo apt install docker.io docker-compose-plugin git htpasswd curl -y

# Enable Docker daemon
sudo systemctl enable docker
sudo systemctl start docker

# Add user to docker group (optional, to avoid sudo)
sudo usermod -aG docker $USER
newgrp docker
```

### 3. Deploy Stack

```bash
# Clone repo
git clone <your-repo-url> ~/homelab
cd ~/homelab

# Restore backup
tar -xzf /tmp/homelab-backup-*.tar.gz

# Verify .env and configs are restored
ls -la
# Should see: .env, windscribe.ovpn, traefik/acme.json, etc.

# Fix permissions
sudo chmod 600 ./traefik/acme.json
sudo chown -R $USER:$USER ./traefik ./crowdsec ./adguard ./homepage
```

### 4. Update Network Configuration

```bash
# On new server, repeat Step 1-2:
# - Set static IP (DHCP reservation)
# - Open firewall ports
# - Fix systemd-resolved port 53 conflict (if needed)

# In router, update port forwarding to NEW server IP
# Example: <OLD_LOCAL_IP> → <NEW_LOCAL_IP>
```

### 5. Launch

```bash
# Pull latest images, then start (requires .env decrypted via git-crypt)
source scripts/lib/compose.sh
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" pull
./scripts/start-homelab.sh

# Verify all services
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" ps

# Check logs
sudo docker compose "${HOMELAB_COMPOSE_ARGS[@]}" logs -f
```

### 6. Verify

```bash
# Test DNS (if AdGuard setup)
nslookup google.com <NEW_LOCAL_IP>

# Test Let's Encrypt (should recognize old certificate)
curl -k https://<YOUR_DDNS_DOMAIN>

# Check Traefik dashboard
# Certificates should still be valid

# Test Stremio
curl https://<STREAMING_DOMAIN>
```

**Note:** Because you transferred `traefik/acme.json`, Let's Encrypt will recognize your certificates and not generate new ones (avoiding rate limits). If you lost the file, delete it and let Traefik generate new certificates:

```bash
rm ./traefik/acme.json
docker compose restart traefik
# Wait 2-3 minutes for new certificates
```

---

## Additional Resources

- **Traefik Docs:** https://doc.traefik.io/traefik/
- **CrowdSec Docs:** https://docs.crowdsec.net/
- **Gluetun Docs:** https://github.com/qdm12/gluetun/wiki
- **DuckDNS:** https://www.duckdns.org/
- **Let's Encrypt:** https://letsencrypt.org/
- **Docker Compose:** https://docs.docker.com/compose/

---

## License

MIT — see [LICENSE](LICENSE). The stack is published as a reference: it
comes with no warranty and no support commitment. Running it is your
responsibility, including complying with your ISP's terms of service and the laws
that apply to VPN usage and media streaming where you live.

---

## Testing and CI

Two suites are manual by design, because both need the live host:

```bash
tests/status/run_all.sh              # per-service health, routers, TLS, WebSockets
tests/status/run_all.sh --service markets -v
audit/run-all.sh                     # network exposure, DNS, firewall, config hygiene
./scripts/firewall-docker-user.sh --status   # Docker → host INPUT rules (the UFW half)
```

CI (`.github/workflows/ci.yml`) runs only what is offline and secret-free: the
nine compose files merge (`--env-file /dev/null`, no interpolation) and
interpolate against `env.example`, every `*.sh` passes `bash -n` and
`shellcheck --severity=error`, and the unit tests that fake their upstreams run
(`markets/tests/test_server.py`, `price-fetcher/tests/test_fetch_prices.sh`).

---

**Last Updated:** 2026-12-10  
**Maintained by:** [Pablo Domínguez Balbás](https://github.com/Pablo-Dominguez)  
**Questions?** Check the [Troubleshooting](#troubleshooting) section or review service-specific logs with `docker compose logs <service-name>`

## Possible next step: a private overlay instead of port forwarding

The public edge (80/443 -> Traefik) is what makes remote access work today, and it
is what the `*-local-only` allowlists, the basic-auth middleware and CrowdSec
exist to guard. A mesh overlay such as Tailscale — or making `wg-easy` the only
way in — would remove the port forwards: no DDNS, no certificate renewals for
names nobody outside should resolve, no NAT-loopback problems when a phone hops
between Wi-Fi and mobile data.

It is not implemented here on purpose: `personal-site` is a genuinely public
portfolio, so the stack needs an internet-facing edge anyway. If you fork this
and everything is private, the overlay is the smaller attack surface.
