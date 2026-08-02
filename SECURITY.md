# Homelab Security Report

_Last reviewed: 2026-06-01_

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
| N1 | **Jackett** (port 9117) and **Stremio addon** (port 8080) published directly on the host via `gluetun` — bypass Traefik auth chain | High | ⚠️ Open | Firewall these ports to LAN only (e.g. `iptables` or router rules). They are media-only services and should never be internet-facing. |
| N2 | **`comet`** router has no auth middleware — publicly accessible over HTTPS | High | ✅ Fixed | Added `traefik.http.routers.comet.middlewares=crowdsec,ratelimit,sec-headers,auth` in `docker-compose.media.yml` |
| N3 | **`wg-easy`** admin UI published on port 51821 with no enforced LAN restriction | Medium | ⚠️ Open | Remove port 51821 from `docker-compose.vpn.yml` once initial setup is complete, or firewall to LAN only |
| N4 | **AdGuard** setup wizard port 3001 still published | Medium | ⚠️ Open | Remove `"3001:3000/tcp"` from `docker-compose.home.yml` if initial setup is complete |
| N5 | **Traefik dashboard** has no IP allowlist — only basic auth protects it | Medium | ⚠️ Open | Add `fava`-style `ipallowlist` middleware restricted to `192.168.0.0/16,10.8.0.0/24` |
| N6 | **`portainer`** and **`homepage`** on ports 9000 / 3005 with no firewall enforcement in compose | 🔵 Low | 🔵 Accepted | These intentionally have no Traefik labels. Ensure host firewall (UFW/iptables) blocks them from WAN. |
| N7 | **Stremio Web UI** (11470) and **Stremio API** routers had no auth — publicly accessible over HTTPS | High | ✅ Fixed | Added `auth` middleware chain (`crowdsec,ratelimit,sec-headers,auth,stremio-headers`) to both routers in `docker-compose.vpn.yml` |

---

## Traefik Configuration

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| T1 | Log level was `DEBUG` — logs full request headers including auth tokens | Medium | ✅ Fixed | Changed to `WARN` in `docker-compose.proxy.yml` |
| T2 | `forwardedheaders.trustedips` covers all RFC1918 (`172.16.0.0/12`, `192.168.0.0/16`) — any LAN host or Docker container can forge `X-Forwarded-For` | Medium | ⚠️ Open | Narrow to the actual upstream proxy IP or the specific Docker bridge subnet. This can undermine `fava`'s `ipallowlist` middleware. |
| T3 | `stremio-headers` middleware uses `accessControlAllowOriginList=*` (wildcard CORS) | Medium | ⚠️ Open | Scope to specific origins (e.g. `https://${STREMIO_DOMAIN}`) once streaming setup is stable |
| T4 | `NO_CORS: 1` in Stremio container disables CORS server-side | Medium | ⚠️ Open | Remove once `accessControlAllowOriginList` is properly scoped (T3) |
| T5 | **All Traefik-exposed routers now use the centralized `auth` middleware chain** — `stremio-web`, `stremio-api`, `comet` previously had no auth | High | ✅ Fixed | All six routers now enforce `crowdsec,ratelimit,sec-headers,auth` (stremio routes additionally keep `stremio-headers`). Centralized `auth` = Basic Auth from `TRAEFIK_BASIC_AUTH_USERS`. |

---

## Container Hardening

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| H1 | **`price-fetcher`** runs as root inside `python:3.11-slim`, writes to financial data folder, then `chown`s the file | Medium | ⚠️ Open | Add `user: "1000:1000"` to the service definition; remove the `chown` line from the command |
| H2 | Multiple services use `:latest` image tags (`crowdsec`, `portainer-ce`, `komga`, `flaresolverr`, `gluetun`, `wg-easy`, `homepage`) | Low | ⚠️ Open | Pin to specific version tags or SHA digests to prevent silent upgrades introducing regressions or CVEs |
| H3 | `stremio-server` runs as root inside the container (volume mounted to `/root/.stremio-server`) | Low | 🔵 Accepted | Upstream image limitation; mitigated by VPN network isolation via `gluetun` |

---

## Audit & Vulnerability Scanning

### 2026-07-25 — Security Audit Completed

A full configuration review was performed against all six `docker-compose.*.yml` files. Results live in [`SECURITY_AUDIT.md`](SECURITY_AUDIT.md).

**What was fixed during this audit:**

| Finding | Change |
|---------|--------|
| Comet router had **no** middleware chain | Added `traefik.http.routers.comet.middlewares=crowdsec,ratelimit,sec-headers,auth` in `docker-compose.media.yml` |
| Stremio Web UI / API routers had no authentication | Added chain `crowdsec,ratelimit,sec-headers,auth,stremio-headers` to both in `docker-compose.vpn.yml` |

**Still open (tracked in SECURITY_AUDIT.md §5):**
- Restrict gluetun host ports (9117/11470/8080) to LAN via firewall (H3)
- Remove AdGuard 3001 + wg-easy 51821 port mappings (M2/M3)
- Add IP allowlist to Traefik dashboard (M1)
- Narrow `forwardedheaders.trustedips` (M4)
- Firewall Portainer 9000 / Homepage 3005 to LAN (H2)

### Vulnerability Scanning Workflow

A periodic CVE scanner is available:

- **`scan-vulnerabilities.sh`** — scans all 17 compose images with Trivy (default) or Grype. Writes `vulnerabilities-report.txt`.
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
| Network exposure | 7 | 2 | 4 | 1 |
| Traefik config | 5 | 2 | 3 | 0 |
| Container hardening | 3 | 0 | 2 | 1 |
| CVE scanning | 13 | 10 | 0 | 3 |
| **Total** | **38** | **21** | **11** | **6** |
