# Homelab Security Report

_Last reviewed: 2026-10-19_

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
| C4 | **`baobab-web`** previously mounted all of `/home/user/` | High | ✅ Fixed | Service commented out pending Traefik auth labels and a scoped volume mount (e.g. `homelab/` only) |
| C5 | **`baobab-web`** re-enable checklist | — | ⚠️ Pending | Before re-enabling: (1) add Traefik labels with `auth` + `crowdsec` + `sec-headers` middlewares; (2) change volume source from `/home/user/` to `/home/user/Documents/homelab` |

---

## Network Exposure

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| N1 | **Jackett** (9117) and **Stremio** (8080/11470) are published directly via `gluetun`, bypassing Traefik | High | ⚠️ Open | `firewall-docker-user.sh` can restrict published ports to LAN/VPN, but it must be installed and verified on the host. |
| N2 | **`comet`** router previously lacked auth middleware | High | ✅ Fixed | Added `traefik.http.routers.comet.middlewares=crowdsec,ratelimit,sec-headers,auth` in `docker-compose.media.yml` |
| N3 | **`wg-easy`** admin UI is published on port 51821 | Medium | ⚠️ Open | The firewall script includes this port; install and verify the host rules, or remove the mapping when no longer needed. |
| N4 | **AdGuard** setup wizard port 3001 was published | Medium | ✅ Fixed | Removed `3001:3000/tcp` from `docker-compose.home.yml`; temporarily restore only if the setup wizard is needed. |
| N5 | **Traefik dashboard** previously lacked an IP allowlist | Medium | ✅ Fixed | Added an IP allowlist for localhost, LAN, WireGuard, and Docker bridge source ranges in `docker-compose.proxy.yml`. |
| N6 | **`portainer`**, **`homepage`**, and other LAN-only services use host-published ports | High | ⚠️ Open | Host port publishing is not LAN-only by itself. Install `firewall-docker-user.sh` and verify reachability from outside the allowed networks. |
| N7 | **Stremio Web UI** and **Stremio API** routers previously lacked auth | High | ✅ Fixed | Added `auth` middleware chain (`crowdsec,ratelimit,sec-headers,auth,stremio-headers`) to both routers in `docker-compose.vpn.yml` |
| N8 | **Nextcloud** previously had no network allowlist | High | ✅ Fixed | Added a Traefik IP allowlist for LAN and WireGuard clients in `docker-compose.nextcloud.yml`; access from outside those networks requires VPN. |

---

## Traefik Configuration

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| T1 | Log level was `DEBUG` — logs full request headers including auth tokens | Medium | ✅ Fixed | Changed to `WARN` in `docker-compose.proxy.yml` |
| T2 | `forwardedheaders.trustedips` covers all RFC1918 (`172.16.0.0/12`, `192.168.0.0/16`) — any LAN host or Docker container can forge `X-Forwarded-For` | Medium | ⚠️ Open | Narrow to the actual upstream proxy IP or the specific Docker bridge subnet. This can undermine `fava`'s `ipallowlist` middleware. |
| T3 | `stremio-headers` middleware uses `accessControlAllowOriginList=*` (wildcard CORS) | Medium | ⚠️ Open | Scope to specific origins (e.g. `https://${STREMIO_DOMAIN}`) once streaming setup is stable |
| T4 | `NO_CORS: 1` in Stremio container disables CORS server-side | Medium | ⚠️ Open | Remove once `accessControlAllowOriginList` is properly scoped (T3) |
| T5 | **Stremio and Comet routers previously had no authentication** | High | ✅ Fixed | Auth-protected Traefik routers use the shared Basic Auth chain; Nextcloud intentionally uses its own login. |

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

## Re-enable Checklist for `baobab-web`

Before uncommenting the service in `docker-compose.home.yml`:

- [ ] Add Traefik labels:
  - `traefik.enable=true`
  - Router with `auth`, `crowdsec`, `ratelimit`, `sec-headers` middlewares
  - TLS via `letsencrypt` resolver
  - Consider adding `ipallowlist` to restrict to LAN + VPN
- [ ] Change volume `source` from `/home/user/` to `/home/user/Documents/homelab` (or narrower)
- [ ] Remove the direct `ports:` mapping (access only via Traefik)

---

## Summary Scorecard

| Category | Total | Resolved ✅ | Open ⚠️ | Accepted 🔵 |
|----------|-------|-------------|---------|------------|
| Secrets in git | 5 | 5 | 0 | 0 |
| Container isolation | 5 | 2 | 2 | 1 |
| Network exposure | 8 | 5 | 3 | 0 |
| Traefik config | 5 | 2 | 3 | 0 |
| Container hardening | 3 | 0 | 2 | 1 |
| CVE scanning | 13 | 10 | 0 | 3 |
| **Total** | **39** | **24** | **10** | **5** |
