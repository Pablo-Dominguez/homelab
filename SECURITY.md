# Homelab Security Report

_Last reviewed: 2026-11-22_

---

## Legend

| Symbol | Meaning |
|--------|---------|
| ✅ | Resolved / mitigated |
| ⚠️ | Open — action required |
| 🔵 | Accepted risk / intentional trade-off |

---

## Secrets & Credentials in Git

| # | Finding | Status | Notes |
|---|---------|--------|-------|
| S1 | `traefik/acme.json` (ACME private key + TLS private keys for all domains) | ✅ | Encrypted via `git-crypt` (`.gitattributes`) |
| S2 | `wireguard/wg0.conf` and `wireguard/wg0.json` (server + client private keys, preshared key) | ✅ | Encrypted via `git-crypt` (`wireguard/*`) |
| S3 | `windscribe.ovpn` (VPN config) | ✅ | Encrypted via `git-crypt` (`*.ovpn`) |
| S4 | `crowdsec/config/local_api_credentials.yaml` and `online_api_credentials.yaml` | ✅ | Encrypted via `git-crypt` (explicit entries in `.gitattributes`) |
| S5 | `.env` (all runtime secrets: DuckDNS token, WireGuard hash, Traefik basic auth, CrowdSec API key, etc.) | ✅ | Encrypted via `git-crypt` |

> **Note:** git-crypt protects secrets *in the remote repository*. Files remain plaintext on the working directory on disk. Host-level access still exposes all secrets.

---

## Container Isolation & Volume Mounts

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| C1 | **`portainer`** mounts `/var/run/docker.sock` directly — bypasses socket-proxy, grants full Docker (= root) API access | High | 🔵 Accepted | Portainer has no supported way to work through the read-limited socket-proxy, so the mount stays (accepted, like C3). Mitigated 2026-11-22: port 9000 is no longer published — the UI is the Traefik router `portainer` on `https://portainer.<DOMAIN>` with `portainer-local-only` (localhost/LAN/WireGuard/Docker), `auth`, `crowdsec`, `ratelimit`, `sec-headers`. Residual: anyone who can log in to Portainer is root-equivalent on this host — 2FA and a strong password are the remaining controls |
| C2 | **`doku`** previously mounted entire host `/` | High | ✅ Fixed | Now mounts only `/var/lib/docker` (read-only) — limits exposure to Docker data only |
| C3 | **`doku`** mounts `/var/run/docker.sock` directly | Medium | 🔵 Accepted | Read-only mount; doku is LAN-only (no Traefik labels). Could be routed via socket-proxy in future. |
| C4 | **`baobab-web`** mounted all of `/home/user/` read-only | Low | ✅ Fixed | Home is mounted **curated** instead: 12 data/cache trees (`Videos`, `Documents`, `Downloads`, `Pictures`, `Music`, `Public`, `Desktop`, `Calibre Library`, `snap`, `.cache`, `.vscode`, `.vscode-server`) → `/storage/home/*`, read-only. The credential trees (`.ssh`, `.gnupg`, `.pki`, `.docker`, `.config`, `.local` — keyrings live in `.local/share/keyrings`) and the shell history files stay outside the container, so a GUI-stack RCE no longer hands over SSH keys or API tokens. Still read-only, publishes no port, and is only reachable through Traefik (`baobab-local-only` ipallowlist + `auth` + `crowdsec` + `ratelimit-gui` + `sec-headers`). Residual: personal data in `Documents`/`Pictures`/…, incidental tool tokens that land in caches, and the repo's own plaintext configs |
| C5 | **`baobab-web`** re-enable checklist | — | ✅ Done | Enabled behind Traefik: router `baobab` on `${BAOBAB_DOMAIN}` (dedicated var, no `ports:` mapping), TLS via `letsencrypt`, middlewares `baobab-local-only,auth,crowdsec,ratelimit-gui,sec-headers` |

---

## Network Exposure

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| N1 | **Jackett** (9117) and **Stremio's streaming API** (11470) are published directly via `gluetun`, bypassing Traefik | High | ⚠️ Open | `firewall-docker-user.sh` can restrict published ports to LAN/VPN, but it must be installed and verified on the host. |
| N2 | **`comet`** addon endpoint (Stremio torrent addon) | High | ✅ Fixed | Traefik `auth` removed: Stremio addon fetches cannot send HTTP basic auth, so it made the addon unusable. Comet now enforces `PUBLIC_API_TOKEN` as a path prefix (`/s/<token>/…`) plus `CONFIGURE_PAGE_PASSWORD` on `/configure`; Traefik still applies CrowdSec, rate limit and security headers. |
| N3 | **`wg-easy`** admin UI was published on port 51821 | Medium | ✅ Fixed | Port 51821 is no longer published: the UI is the Traefik router `wg` on `https://wg.<DOMAIN>` (`wg-local-only` allowlist + `auth` + `crowdsec` + `ratelimit` + `sec-headers`), so private-key exports sit behind an additional authentication layer. Only the tunnel (`51820/udp`) stays host-published — Traefik cannot proxy WireGuard |
| N4 | **AdGuard** setup wizard port 3001 was published | Medium | ✅ Fixed | Removed `3001:3000/tcp` from `docker-compose.home.yml`; temporarily restore only if the setup wizard is needed. |
| N5 | **Traefik dashboard** previously lacked an IP allowlist | Medium | ✅ Fixed | Added an IP allowlist for localhost, LAN, WireGuard, and Docker bridge source ranges in `docker-compose.proxy.yml`. |
| N6 | **`portainer`**, **`homepage`**, **`komga`**, **AdGuard** and **`wg-easy`** used host-published ports for their admin UIs | High | ⚠️ Open | Partially fixed (2026-11-22): Portainer (9000), Komga (8081), the AdGuard dashboard (3002) and wg-easy (51821) publish **no port** any more — they are Traefik routers on `portainer|komga|adguard|wg.<DOMAIN>` behind per-router `ipallowlist` + `crowdsec` (+ `auth` except Komga). Still host-published **by design** (no Traefik labels, LAN only): `homepage` 3005 and `doku` 9090. Install `firewall-docker-user.sh` — its `LAN_ONLY_TCP` is now `(3005 9090 9117 11470)` — and verify from outside the allowed networks |
| N7 | **Stremio Web UI** and **Stremio API** routers previously lacked auth | High | ✅ Fixed | Web UI keeps `auth` (`crowdsec,ratelimit,sec-headers,auth,stremio-headers`); the API router's `auth` made playback impossible → replaced by an IP allowlist, see N9 |
| N8 | **Nextcloud** previously had no network allowlist | High | ✅ Fixed | Added a Traefik IP allowlist for LAN and WireGuard clients in `docker-compose.nextcloud.yml`; access from outside those networks requires VPN. |
| N9 | **Stremio streaming API** (11470) sat behind HTTP basic auth — every playback, subtitle hash lookup and stats request failed with `401` | High | ✅ Fixed | Player requests (`<video>`/HLS, `/settings`, `/stats.json`, `/opensubHash`) cannot send basic auth. Removed `auth` from the `stremio-api` router and added `stremio-api-local-only` (`ipallowlist`: localhost, LAN, WireGuard, Docker ranges), keeping `crowdsec,ratelimit,sec-headers`. Remote viewing needs the VPN or an added source IP. |
| N10 | **Flat `proxy_network`** — every app, both Postgres instances, both Redis instances and the admin UIs shared one bridge network | High | ✅ Fixed | DB/Redis moved to `internal: true` networks; see N11 |
| N11 | **Immich / Nextcloud DB + Redis were reachable from any edge container** | High | ✅ Fixed | `immich-postgres`/`immich-redis` → `backend-immich`; `nextcloud-postgres`/`nextcloud-redis` → `backend-nextcloud` (both `internal: true`, no gateway). Only `immich-server`/`nextcloud-app` are also attached, over a second interface that keeps Traefik routing and outbound internet |
| N12 | **`comet`** — the only internet-facing service without a Traefik IP allowlist — sat on the flat edge network | High | ✅ Fixed | Moved to its own `comet-net`, shared only with `traefik` (routing) and `gluetun` (Jackett at `:9117`). It can no longer reach fava/baobab/immich/nextcloud, the admin UIs or either backend |
| N13 | **`immich-redis`** was unauthenticated | Medium | ✅ Fixed | Now runs `redis-server --requirepass ${REDIS_PASSWORD}`; `immich-server` receives `REDIS_PASSWORD` and the healthcheck authenticates. `nextcloud-redis` stays password-less on purpose: Nextcloud persists the password in `config.php` and the image only applies `REDIS_HOST_PASSWORD` on a first install, so enabling auth on the existing instance requires `occ config:system:set redis password`. Its isolation is the internal `backend-nextcloud` network |

> **Comet token caveat:** `/s/<token>` is a bearer secret carried in the URL, so it appears in
> `traefik/logs/access.log` and in Comet's request log (`docker logs comet`). Treat both as
> sensitive; to rotate, change `PUBLIC_API_TOKEN` in `.env`, restart, and re-install the addon
> from `https://<comet host>/configure` (the page injects the `/s/<token>` prefix automatically).

---

## Traefik Configuration

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| T1 | Log level was `DEBUG` — logs full request headers including auth tokens | Medium | ✅ Fixed | Changed to `WARN` in `docker-compose.proxy.yml` |
| T2 | `forwardedheaders.trustedips` covers all RFC1918 (`172.16.0.0/12`, `192.168.0.0/16`) — any LAN host or Docker container can forge `X-Forwarded-For` | Medium | ✅ Fixed | Narrowed to `127.0.0.1/32,172.16.0.0/12`. `192.168.0.0/16` was dropped: the 80/443 entrypoints use `mode: host`, so LAN clients connect directly and the real peer IP is preserved — trusting their XFF only allowed spoofing the `ipallowlist` middlewares. `172.16.0.0/12` stays because container→host calls (e.g. Stremio's `SERVER_URL`) are SNATed to the Docker bridge gateway. |
| T3 | `stremio-headers` middleware uses `accessControlAllowOriginList=*` (wildcard CORS) | Medium | ⚠️ Open | Scope to specific origins (e.g. `https://${STREMIO_DOMAIN}`) once streaming setup is stable |
| T4 | `NO_CORS: 1` in Stremio container disables CORS server-side | Medium | ⚠️ Open | Remove once `accessControlAllowOriginList` is properly scoped (T3) |
| T5 | **Stremio and Comet routers previously had no authentication** | High | ✅ Fixed | HTML/UI routers use the shared Basic Auth chain; the Stremio streaming API uses an IP allowlist because players cannot send basic auth (N9), and Comet uses `PUBLIC_API_TOKEN` (N2). Nextcloud uses its own login. |
| T6 | **GUI-over-VNC** (`baobab`) sat behind the shared `ratelimit` (`average=20`, `burst=50`) | High | ✅ Fixed | A noVNC page load fires ~65 ES-module requests inside one second and then opens `/websockify`; the shared bucket was already drained, so the WebSocket handshake was answered `429` and the UI never connected (the browser shows "failed to connect to server" on every reload — proven in `traefik/logs/access.log`: module GET burst at `11:58:24-25`, then `GET /websockify` `429`). The router now uses `ratelimit-gui` (`average=150`, `burst=300`, defined in `docker-compose.proxy.yml`) — the same control, sized for GUI asset bursts. |
| T7 | Test **`whoami`** service exposed a public router | Low | ✅ Fixed | Removed from `docker-compose.proxy.yml`; nothing referenced it |
| T8 | TLS 1.0/1.1 were still negotiable | Low | ✅ Fixed | `tls.options.default.minVersion: VersionTLS12` in `traefik/dynamic/tls.yml` (file provider, mounted read-only at `/etc/traefik/dynamic`) applies the `default` TLS options to every router (none override them). It cannot be a `--tls.options.*` CLI flag (Traefik v3's static decoder has no `tls` node; the container dies with "field not found, node: tls") nor a Docker label (the label decoder only accepts `traefik.tls.stores.default`) |
| T9 | `sec-headers` lacked HSTS subdomains, Referrer-Policy and Permissions-Policy | Low | ✅ Fixed | Added `stsIncludeSubdomains=true`, `referrerPolicy=no-referrer`, `permissionsPolicy=geolocation=(), microphone=(), camera=()` |

---

## Container Hardening

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| H1 | **`price-fetcher`** ran as root inside `python:3.11-slim`, wrote to the financial data folder, then `chown`ed the file | Medium | ✅ Fixed | Now `user: "1000:1000"` with `HOME=/tmp/price-fetcher` and `pip install --user` (the image's `/root` is unreadable for uid 1000), invoking `pricehist` by absolute path; the `chown` step is gone because the process already writes as user. It can only touch what user can |
| H2 | Multiple services use `:latest` image tags (`crowdsec`, `portainer-ce`, `komga`, `flaresolverr`, `gluetun`, `wg-easy`, `homepage`) | Low | ⚠️ Open | Pin to specific version tags or SHA digests to prevent silent upgrades introducing regressions or CVEs |
| H3 | `stremio-server` runs as root inside the container (volume mounted to `/root/.stremio-server`) | Low | 🔵 Accepted | Upstream image limitation; mitigated by VPN network isolation via `gluetun` |
| H4 | **No `.dockerignore`** — the `stremio` build context (`build: .`) was the whole repo, including the decrypted `.env`, data dirs and git-crypt blobs | Medium | ✅ Fixed | Added `.dockerignore` that denies the entire context (`*` + `!Dockerfile`). The Dockerfile only runs `apk`/`RUN` and never `COPY`s, so nothing is lost |
| H5 | **World-readable secrets on disk** — `wireguard/wg0.json`, `comet-data/comet.db*`, CrowdSec LAPI credentials, `stremio-data/httpsCert.json` and the bean ledgers were `0644`; `wireguard/` and `traefik/logs/` were `0755` | Medium | ✅ Fixed | `chmod 600` on the files and `chmod 700` on the two dirs; `start-homelab.sh` now preflights `wireguard/wg0.json`, `crowdsec/config/local_api_credentials.yaml` and `traefik/logs`. Residual: `komga/config/sessions.sqlite*` are `root:root 0644` and need `sudo chmod 600` |
| H6 | **`adguardhome`** ran as root and rewrote its git-crypt-tracked config through `renameio` (temp file + rename, mode `0600`), so every save left a **new** `root:root 0600` inode at `adguard/conf/AdGuardHome.yaml` and `git add` as user failed with "Permission denied" | Medium | ✅ Fixed | Runs as `user: "1000:1000"` (same pattern as H1), so AdGuard's atomic rewrites stay user-owned and git-crypt/git keep working; `sysctls: net.ipv4.ip_unprivileged_port_start=0` (already Moby's default in a private netns) keeps `:53`/`:80` bindable, and the image's CMD already passes `--no-check-update`, so nothing rewrites the binary. `start-homelab.sh` refuses to start unless `adguard/conf` + `adguard/work` are uid-1000-owned **recursively** — a left-over root-owned config would make AdGuard abort while parsing it, i.e. no LAN DNS |

---

## Audit & Vulnerability Scanning

### 2026-10-19 — Security Configuration Review

A configuration review was performed against the split Compose files. Results live in [`SECURITY_AUDIT.md`](SECURITY_AUDIT.md).

**What was fixed during this audit:**

| Finding | Change |
|---------|--------|
| AdGuard setup wizard was host-published | Removed the `3001:3000/tcp` mapping from `docker-compose.home.yml` |
| Traefik dashboard was missing an IP allowlist | Added a LAN/WireGuard allowlist in `docker-compose.proxy.yml` |
| Nextcloud was reachable from the public internet | Added a LAN/WireGuard allowlist in `docker-compose.nextcloud.yml` |
| LAN-only Docker-published ports had no repository firewall helper | Added `firewall-docker-user.sh`; it must still be installed and verified on the host |

**Still open:**
- Install the host firewall helper to restrict LAN-only published ports, including 9117/11470, 51821, 9000, and 3005.
- Scope Stremio's wildcard CORS configuration and revisit `NO_CORS` (T3/T4).
- Review Portainer's direct Docker socket mount (C1).

### 2026-11-22 — Hardening pass (Phase 0/1)

Applied without changing any access URL (no new subdomains required):

| Change | Detail |
|--------|--------|
| Comet isolated | Moved off `proxy_network` to `comet-net`, shared only with `traefik` + `gluetun` (N12) |
| DB/Redis isolated | Immich and Nextcloud Postgres/Redis now live on `internal: true` backends (N10/N11) |
| Redis auth | `immich-redis` requires `REDIS_PASSWORD`; `start-homelab.sh` refuses to start without it (N13) |
| Secret file modes | `chmod 600` on secrets, `chmod 700` on `wireguard/` + `traefik/logs/`; preflighted by `start-homelab.sh` (H5) |
| Build context | `.dockerignore` denies the whole `stremio` context (H4) |
| Traefik | `trustedips` narrowed (T2), TLS ≥ 1.2 (T8), extra security headers (T9), `whoami` removed (T7) |
| Nextcloud | `TRUSTED_PROXIES=172.16.0.0/12` so Traefik's `X-Forwarded-*` headers are honoured |

**Deliberately deferred:**

- **T3/T4 (CORS):** scoping `accessControlAllowOriginList` and removing `NO_CORS` can break video playback; needs a live playback test first.
- **`homepage` + socket-proxy:** `homepage/config/docker.yaml` exists, so the Docker widget is in use and `homepage` keeps `docker-socket`. The proxy still permits `GET` on the whole `/containers` API; a restricting proxy image is a later change.
- **Root-owned modes:** `komga/config/sessions.sqlite*` are `root:root 0644`; tighten with `sudo chmod 600`.

### 2026-11-22 — Hardening pass (Phase 2: admin UIs behind Traefik, non-root jobs)

| Change | Detail |
|--------|--------|
| Admin UIs routed, not published | `portainer` (was 9000), `komga` (was 8081), the AdGuard dashboard (was 3002) and the wg-easy UI (was 51821) publish **no host port** any more: each is a Traefik router on `portainer\|komga\|adguard\|wg.<ADMIN_DOMAIN>` (see the hostname row below), TLS via `letsencrypt`, inside a per-router `ipallowlist` (localhost, LAN, WireGuard, Docker) with `crowdsec` + `ratelimit` + `sec-headers` (N3/N6) |
| No new secrets or `.env` entries | Hostnames derive from `${ADMIN_DOMAIN:-${STREAMING_DOMAIN}}` — `ADMIN_DOMAIN` is an optional override with a nested default, so nothing had to be added to `.env`, DuckDNS or the certificates. The first attempt used `<name>.${DOMAIN}` and had to be reverted, see the follow-up row |
| Where `auth` sits | `portainer`, `adguard` and `wg` keep the shared basic `auth` on top of their own logins (browser-only surfaces; Portainer is root-equivalent, wg-easy hands out client private keys). `komga` deliberately has **none** — OPDS/mobile reader clients cannot send HTTP basic auth, so its own login plus the allowlist are the controls (same rule as Nextcloud) |
| `price-fetcher` non-root | `user: "1000:1000"`, `HOME=/tmp/price-fetcher`, `pip install --user`, absolute-path invocation, `chown` step removed (H1) |
| `adguardhome` non-root (permanent fix) | `user: "1000:1000"` + pinned `net.ipv4.ip_unprivileged_port_start=0`: AdGuard saves through `renameio` (temp file + rename, mode `0600`), so as root each save replaced the git-crypt-tracked config with a **new root-owned inode** and `git add` failed as user. Hand-`chown`ing could not hold (the next save undid it) and a directory default ACL cannot help (the requested `0600` zeroes the ACL mask). `start-homelab.sh` now preflights recursive uid-1000 ownership of `adguard/conf`/`adguard/work`, and `tests/status` asserts the container user (H6) |
| Firewall + audits synced | `firewall-docker-user.sh` `LAN_ONLY_TCP=(3005 9090 9117 11470)`; `audit/scan-internal-ports.sh` now asserts 3001/3002/8080/8081/9000/51821 are **closed**, probing with `nc` (the old `curl … \|\| echo ERR` yielded `000ERR` and reported closed ports as open); `tests/status` gained `check_port_closed`, `check_routed_through_traefik` and `check_no_published_ports` |
| Verified live (2026-11-22 22:15) | Host listeners are only `22, 53, 80, 443, 3005, 9090, 9117, 11470` — 3002/8081/9000/51821 are gone. `openssl s_client` shows Let's Encrypt SANs for `adguard.`/`komga.<DOMAIN>` (issued 20:07 UTC, 90-day). From the LAN, with certificates validated (no `-k`): `komga.` → `200`, `portainer.`/`adguard.`/`wg.` → `401`. The same names fetched through public DNS answer `403` **by design** (hairpin NAT makes a LAN client look WAN-sourced, so the allowlist rejects it), which is why `tests/status` now asserts routers with `check_router` (`curl --resolve` to `192.168.1.100`) instead of trusting DNS. `audit/scan-internal-ports.sh`: 13 pass / 2 warn / **0 fail** |
| Dual-homed routing fix | `nextcloud-app` and `immich-server` gained `traefik.docker.network=proxy_network`. Without it the Docker provider sometimes picked the `backend-*` address, which Docker's isolation chains silently DROP: `<DOMAIN>/nextcloud` then hung for Traefik's 30 s dial timeout and returned `504`, while the same request straight to the container answered in 20 ms (access log: backend `http://172.18.0.4:80`, `30001ms`) |
| Admin-UI hostnames moved (follow-up, 22:35) | Those `401`/`200` results were measured with `curl --resolve`, which pins the name to the LAN IP — a browser cannot do that. In real browsing all four answered **`403`**: AdGuard rewrites only `*.<STREAMING_DOMAIN>` (plus the bare `<DOMAIN>` apex), so `<name>.<DOMAIN>` resolved to the WAN IP `203.0.113.10` from the LAN, hairpinned, and the `ipallowlist` rejected the WAN-sourced request. The routers are now `adguard\|komga\|portainer\|wg.<ADMIN_DOMAIN>` = `…example.duckdns.org`, which the wildcard rewrite maps to `192.168.1.100` (verified with `dig @192.168.1.100`, old names still answering the WAN IP); each name gets its own Let's Encrypt cert from the same resolver. `nextcloud`/`dashboard` stay on the `<DOMAIN>` apex because `stremio-api` claims every path of the `<STREAMING_DOMAIN>` apex |

**Still open after Phase 2:** T3/T4 (CORS — needs a playback test), C1 (Portainer's socket mount — accepted), H2 (`:latest` tags), the `homepage` socket-proxy image, `komga/config/sessions.sqlite*` modes.

### Vulnerability Scanning Workflow

A periodic CVE scanner is available:

- **`scan-vulnerabilities.sh`** — scans registry images derived from the split Compose files with Trivy (default) or Grype. JSON reports are supported by the parser; failed image scans now fail the run rather than silently producing an incomplete report. Generated reports and stderr logs are ignored by Git.
- **`SECURITY_CVE_TRACKER.md`** — persistent record of CVEs (ID, severity, affected image/service, detection date, remediation status) + full remediation workflow.
- Recommended cron: weekly — see `SECURITY_CVE_TRACKER.md §4.4`.

---

## `baobab-web` Access Controls (C4/C5)

`baobab-web` is enabled in `docker-compose.home.yml` and is reachable **only** through Traefik:

- [x] `traefik.enable=true`, router `baobab` with rule `Host(${BAOBAB_DOMAIN})`, entrypoint `websecure`, TLS via the `letsencrypt` resolver
- [x] Middleware chain `baobab-local-only,auth,crowdsec,ratelimit-gui,sec-headers` — the allowlist restricts it to localhost, LAN (`192.168.0.0/16`), WireGuard (`10.8.0.0/24`) and Docker ranges. `ratelimit-gui` (not the shared `ratelimit`) is required: a noVNC page load fires ~65 module requests in a second and then the `/websockify` handshake, which the small bucket answered `429` (T6)
- [x] No `ports:` mapping — nothing listens on the host, so `http://<host>:5800` no longer exists
- [x] Host paths mounted read-only below the scanned `/storage`: 12 curated home trees under `/storage/home/*` (`Videos`, `Documents`, `Downloads`, `Pictures`, `Music`, `Public`, `Desktop`, `Calibre Library`, `snap`, `.cache`, `.vscode`, `.vscode-server`), plus `/mnt/disk1`, `/mnt/disk2`, `/var/log`
- [x] `/storage` itself is a bind mount of the **root-owned `/srv/baobab`** on the host root filesystem — no host data is reachable through it, and `./start-homelab.sh` refuses to start unless it holds only the bind-mount targets Docker creates (`home`, `disk1`, `disk2`, `log`, plus the curated trees under `home`). It is not `:ro` only because Docker has to create those targets inside it; mode `0755` `root:root` already denies uid 1000 any write. It is required for correctness, not for access: baobab's GUI-started scans skip children on another device (`ScanFlags.EXCLUDE_MOUNTS` unless `--all-file-systems`), so with `/storage` on the container overlayfs every rescan from the web UI showed the 12 curated trees as empty 4 KB folders (AGENTS.md, `baobab-web` wiring quirks)
- [x] `USER_ID`/`GROUP_ID=1000` so the GUI keeps writing `./baobab/config` as the host user
- [x] `WEB_FILE_MANAGER=0` / `WEB_TERMINAL=0` are set, but they are v3-era switches and **no-ops** in baseimage-gui 4.x. The real control is that this image has no taskbar or launcher: the served `/`, `app/ui.js` and `app/webdata.js` expose no file-manager/terminal surface, so a browser session cannot be turned into a shell (verified 2026-11-22). The vars stay pinned in case a baseimage bump reintroduces a launcher
- [x] Narrowing done (closes C4): the whole-home `/home/user:ro` mount is gone. `.ssh`, `.gnupg`, `.pki`, `.docker`, `.config`, `.local` (keyrings) and `.*_history` are **not** mounted — the app runs as uid 1000, so anything mounted is readable through it

Verification after a rebuild:

```sh
docker exec baobab-web ls /storage                 # home, disk1, disk2, log
docker exec baobab-web ls /storage/home            # the 12 curated home trees
docker exec baobab-web stat -c '%d %n' /storage /storage/home /storage/home/Documents
#   -> all three must print the SAME device number; otherwise GUI-started
#      scans (This Device tiles, Reload, recent locations) silently skip the
#      curated trees and the UI shows them as 4 KB folders.
docker exec baobab-web sh -c 'getent passwd app'   # must show uid 1000
docker inspect baobab-web --format '{{json .HostConfig.PortBindings}}'   # {}
```

---

## Summary Scorecard

| Category | Total | Resolved ✅ | Open ⚠️ | Accepted 🔵 |
|----------|-------|-------------|---------|------------|
| Secrets in git | 5 | 5 | 0 | 0 |
| Container isolation | 5 | 2 | 0 | 3 |
| Network exposure | 13 | 11 | 2 | 0 |
| Traefik config | 9 | 7 | 2 | 0 |
| Container hardening | 5 | 3 | 1 | 1 |
| CVE scanning | 13 | 10 | 0 | 3 |
| **Total** | **50** | **38** | **5** | **7** |
