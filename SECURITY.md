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
| C1 | **`portainer`** mounts `/var/run/docker.sock` directly — bypasses socket-proxy, grants full Docker (= root) API access | High | ⚠️ Open | Route through `socket-proxy` with only necessary permissions, or accept as a known local-only risk and ensure port 9000 is firewalled to LAN |
| C2 | **`doku`** previously mounted entire host `/` | High | ✅ Fixed | Now mounts only `/var/lib/docker` (read-only) — limits exposure to Docker data only |
| C3 | **`doku`** mounts `/var/run/docker.sock` directly | Medium | 🔵 Accepted | Read-only mount; doku is LAN-only (no Traefik labels). Could be routed via socket-proxy in future. |
| C4 | **`baobab-web`** mounted all of `/home/user/` read-only | Low | ✅ Fixed | Home is mounted **curated** instead: 12 data/cache trees (`Videos`, `Documents`, `Downloads`, `Pictures`, `Music`, `Public`, `Desktop`, `Calibre Library`, `snap`, `.cache`, `.vscode`, `.vscode-server`) → `/storage/home/*`, read-only. The credential trees (`.ssh`, `.gnupg`, `.pki`, `.docker`, `.config`, `.local` — keyrings live in `.local/share/keyrings`) and the shell history files stay outside the container, so a GUI-stack RCE no longer hands over SSH keys or API tokens. Still read-only, publishes no port, and is only reachable through Traefik (`baobab-local-only` ipallowlist + `auth` + `crowdsec` + `ratelimit-gui` + `sec-headers`). Residual: personal data in `Documents`/`Pictures`/…, incidental tool tokens that land in caches, and the repo's own plaintext configs |
| C5 | **`baobab-web`** re-enable checklist | — | ✅ Done | Enabled behind Traefik: router `baobab` on `${BAOBAB_DOMAIN}` (dedicated var, no `ports:` mapping), TLS via `letsencrypt`, middlewares `baobab-local-only,auth,crowdsec,ratelimit-gui,sec-headers` |

---

## Network Exposure

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| N1 | **Jackett** (9117) and **Stremio** (8080/11470) are published directly via `gluetun`, bypassing Traefik | High | ⚠️ Open | `firewall-docker-user.sh` can restrict published ports to LAN/VPN, but it must be installed and verified on the host. |
| N2 | **`comet`** addon endpoint (Stremio torrent addon) | High | ✅ Fixed | Traefik `auth` removed: Stremio addon fetches cannot send HTTP basic auth, so it made the addon unusable. Comet now enforces `PUBLIC_API_TOKEN` as a path prefix (`/s/<token>/…`) plus `CONFIGURE_PAGE_PASSWORD` on `/configure`; Traefik still applies CrowdSec, rate limit and security headers. |
| N3 | **`wg-easy`** admin UI is published on port 51821 | Medium | ⚠️ Open | The firewall script includes this port; install and verify the host rules, or remove the mapping when no longer needed. |
| N4 | **AdGuard** setup wizard port 3001 was published | Medium | ✅ Fixed | Removed `3001:3000/tcp` from `docker-compose.home.yml`; temporarily restore only if the setup wizard is needed. |
| N5 | **Traefik dashboard** previously lacked an IP allowlist | Medium | ✅ Fixed | Added an IP allowlist for localhost, LAN, WireGuard, and Docker bridge source ranges in `docker-compose.proxy.yml`. |
| N6 | **`portainer`**, **`homepage`**, and other LAN-only services use host-published ports | High | ⚠️ Open | Host port publishing is not LAN-only by itself. Install `firewall-docker-user.sh` and verify reachability from outside the allowed networks. |
| N7 | **Stremio Web UI** and **Stremio API** routers previously lacked auth | High | ✅ Fixed | Web UI keeps `auth` (`crowdsec,ratelimit,sec-headers,auth,stremio-headers`); the API router's `auth` made playback impossible → replaced by an IP allowlist, see N9 |
| N8 | **Nextcloud** previously had no network allowlist | High | ✅ Fixed | Added a Traefik IP allowlist for LAN and WireGuard clients in `docker-compose.nextcloud.yml`; access from outside those networks requires VPN. |
| N9 | **Stremio streaming API** (11470) sat behind HTTP basic auth — every playback, subtitle hash lookup and stats request failed with `401` | High | ✅ Fixed | Player requests (`<video>`/HLS, `/settings`, `/stats.json`, `/opensubHash`) cannot send basic auth. Removed `auth` from the `stremio-api` router and added `stremio-api-local-only` (`ipallowlist`: localhost, LAN, WireGuard, Docker ranges), keeping `crowdsec,ratelimit,sec-headers`. Remote viewing needs the VPN or an added source IP. |

> **Comet token caveat:** `/s/<token>` is a bearer secret carried in the URL, so it appears in
> `traefik/logs/access.log` and in Comet's request log (`docker logs comet`). Treat both as
> sensitive; to rotate, change `PUBLIC_API_TOKEN` in `.env`, restart, and re-install the addon
> from `https://<comet host>/configure` (the page injects the `/s/<token>` prefix automatically).

---

## Traefik Configuration

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| T1 | Log level was `DEBUG` — logs full request headers including auth tokens | Medium | ✅ Fixed | Changed to `WARN` in `docker-compose.proxy.yml` |
| T2 | `forwardedheaders.trustedips` covers all RFC1918 (`172.16.0.0/12`, `192.168.0.0/16`) — any LAN host or Docker container can forge `X-Forwarded-For` | Medium | ⚠️ Open | Narrow to the actual upstream proxy IP or the specific Docker bridge subnet. This can undermine `fava`'s `ipallowlist` middleware. |
| T3 | `stremio-headers` middleware uses `accessControlAllowOriginList=*` (wildcard CORS) | Medium | ⚠️ Open | Scope to specific origins (e.g. `https://${STREMIO_DOMAIN}`) once streaming setup is stable |
| T4 | `NO_CORS: 1` in Stremio container disables CORS server-side | Medium | ⚠️ Open | Remove once `accessControlAllowOriginList` is properly scoped (T3) |
| T5 | **Stremio and Comet routers previously had no authentication** | High | ✅ Fixed | HTML/UI routers use the shared Basic Auth chain; the Stremio streaming API uses an IP allowlist because players cannot send basic auth (N9), and Comet uses `PUBLIC_API_TOKEN` (N2). Nextcloud uses its own login. |
| T6 | **GUI-over-VNC** (`baobab`) sat behind the shared `ratelimit` (`average=20`, `burst=50`) | High | ✅ Fixed | A noVNC page load fires ~65 ES-module requests inside one second and then opens `/websockify`; the shared bucket was already drained, so the WebSocket handshake was answered `429` and the UI never connected (the browser shows "failed to connect to server" on every reload — proven in `traefik/logs/access.log`: module GET burst at `11:58:24-25`, then `GET /websockify` `429`). The router now uses `ratelimit-gui` (`average=150`, `burst=300`, defined in `docker-compose.proxy.yml`) — the same control, sized for GUI asset bursts. |

---

## Container Hardening

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| H1 | **`price-fetcher`** runs as root inside `python:3.11-slim`, writes to financial data folder, then `chown`s the file | Medium | ⚠️ Open | Add `user: "1000:1000"` to the service definition; remove the `chown` line from the command |
| H2 | Multiple services use `:latest` image tags (`crowdsec`, `portainer-ce`, `komga`, `flaresolverr`, `gluetun`, `wg-easy`, `homepage`) | Low | ⚠️ Open | Pin to specific version tags or SHA digests to prevent silent upgrades introducing regressions or CVEs |
| H3 | `stremio-server` runs as root inside the container (volume mounted to `/root/.stremio-server`) | Low | 🔵 Accepted | Upstream image limitation; mitigated by VPN network isolation via `gluetun` |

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
- Install the host firewall helper to restrict LAN-only published ports, including 9117/11470/8080, 51821, 9000, and 3005.
- Narrow `forwardedheaders.trustedips` (T2).
- Scope Stremio's wildcard CORS configuration and revisit `NO_CORS` (T3/T4).
- Review Portainer's direct Docker socket mount (C1).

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
| Container isolation | 5 | 2 | 1 | 2 |
| Network exposure | 9 | 6 | 3 | 0 |
| Traefik config | 5 | 2 | 3 | 0 |
| Container hardening | 3 | 0 | 2 | 1 |
| CVE scanning | 13 | 10 | 0 | 3 |
| **Total** | **40** | **25** | **9** | **6** |
