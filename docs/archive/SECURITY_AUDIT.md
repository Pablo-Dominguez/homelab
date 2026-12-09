# Security Audit Report — Homelab

_Updated: 2026-10-19_
_Scope: Split Compose configuration and firewall helper review; host firewall/runtime state not verified._

## 1. Services Exposed via Traefik

| # | Service | Router | Host / Rule | Exposure | Authentication / controls | Risk |
|---|---------|--------|-------------|-----------|---------------------------|------|
| 1 | **Traefik Dashboard** | `api` | `DOMAIN` + `/dashboard` or `/api` | LAN/VPN allowlist | Basic Auth + IP allowlist | Low — allowlist is defense in depth |
| 2 | **whoami** (test) | `whoami` | `DOMAIN` + `/whoami` | Public internet | Basic Auth | Low — remove if no longer needed |
| 3 | **Stremio Web UI** | `stremio-web` | `STREMIO_DOMAIN` | Public internet | Basic Auth + CrowdSec/rate limit | Medium — wildcard CORS remains open |
| 4 | **Stremio Streaming API** | `stremio-api` | `STREAMING_DOMAIN` | Public internet | Basic Auth + CrowdSec/rate limit | Medium — wildcard CORS remains open |
| 5 | **Comet (Jackett addon)** | `comet` | `STREMIO_JACKETT_DOMAIN` | Public internet | Basic Auth + CrowdSec/rate limit | Medium — public route, but authenticated |
| 6 | **Fava (Beancount)** | `fava` | `FAVA_DOMAIN` | LAN/VPN allowlist | Basic Auth + IP allowlist | Low — restricted |
| 7 | **Nextcloud** | `nextcloud` | `DOMAIN` + `/nextcloud` | LAN/VPN allowlist | Nextcloud login + IP allowlist | Low — remote clients must use WireGuard |

## 2. Services Published Directly on the Host

Host-published ports are **not LAN-only by virtue of Compose**. Their effective reachability depends on host/router firewall rules. `firewall-docker-user.sh` can restrict these ports, but this review did not install or verify it.

| # | Service | Port(s) | Authentication | Risk |
|---|---------|----------|----------------|------|
| 1 | **Homepage** | 3005 | None (dashboard links) | Low — host firewall required |
| 2 | **Portainer** | 9000 | Portainer login | High — direct Docker socket; host firewall required |
| 3 | **AdGuard Home** | 53, 3002 | Dashboard login | Medium — setup wizard port 3001 is no longer published |
| 4 | **wg-easy Admin UI** | 51821 | Web UI password | Medium — host firewall required |
| 5 | **WireGuard VPN** | 51820/udp | WireGuard keys | Low — intended public tunnel endpoint |
| 6 | **Komga** | 8081 | Komga login | Medium — host firewall required |
| 7 | **Doku** | 9090 | None | Medium — Docker socket read-only mount; host firewall required |
| 8 | **Jackett** (via gluetun) | 9117 | Optional Jackett login | High — bypasses Traefik; host firewall required |
| 9 | **Stremio** (via gluetun) | 11470, 8080 | No service login | High — bypasses Traefik; host firewall required |
| 10 | **FlareSolverr** | 8191 (commented out) | None | Low — disabled |

## 3. Exposure Summary

| Exposure | Count | Services |
|----------|-------|----------|
| Public internet via Traefik | 4 | whoami, stremio-web, stremio-api, comet |
| LAN/VPN restricted via Traefik | 3 | Dashboard, Fava, Nextcloud |
| Host-published; firewall state unverified | 8 | Homepage, Portainer, AdGuard, wg-easy, Komga, Doku, Jackett, Stremio |
| Public VPN endpoint | 1 | WireGuard (51820/udp) |

## 4. Current Open Findings

| Severity | Findings |
|----------|----------|
| High | Host-published ports need firewall enforcement; Portainer has direct Docker socket access |
| Medium | Broad forwarded-header trust, wildcard Stremio CORS, and `NO_CORS` configuration |
| Low | Public whoami test route |

## 5. Remediation and Status

### Open

- **Host-published ports:** Install with `sudo ./scripts/firewall-docker-user.sh --install-system` (deploys a root-owned copy to `/usr/local/sbin/homelab-firewall`; plain `--install` leaves root executing the user-writable repo copy), then verify its `DOCKER-USER` rules with `--status` and test from an untrusted network. Do not treat these ports as protected until host installation is confirmed. The helper restricts published host ports using conntrack's original destination port.
- **Portainer:** Its direct Docker socket mount grants control of the Docker daemon. Keep port 9000 restricted and consider a least-privilege socket-proxy configuration.
- **Forwarded headers:** Narrow `forwardedheaders.trustedips` from broad RFC1918 ranges to trusted upstreams/subnets; LAN clients in trusted ranges may otherwise supply forged forwarded headers.
- **Stremio CORS:** Replace wildcard `accessControlAllowOriginList=*` with known origins and reassess `NO_CORS`.
- **whoami:** Remove the public test route when it is no longer needed.

### Fixed in the current Compose configuration

- The Traefik dashboard has a LAN/WireGuard IP allowlist in addition to Basic Auth.
- Nextcloud has a LAN/WireGuard IP allowlist; off-network clients must connect through WireGuard.
- AdGuard setup port 3001 is no longer published.
- Stremio and Comet routers use the shared Basic Auth middleware chain.

## 6. Access Control

Traefik Basic Auth is centralized through the shared `auth` middleware for the dashboard, whoami, Stremio, and Comet. Fava also has an IP allowlist. Nextcloud intentionally handles authentication itself and adds a Traefik IP allowlist rather than a second Basic Auth prompt.

Basic Auth returns HTTP 401 with a `WWW-Authenticate` challenge, after which browsers retry the original URL. It does not provide 2FA or per-service authorization; an SSO/forward-auth service may be reconsidered if the number of users or access-control needs grow.

The dashboard and Nextcloud allowlists currently include localhost, `192.168.0.0/16`, WireGuard `10.8.0.0/24`, and Docker `172.16.0.0/12`. The wide Docker range should be reviewed alongside Traefik's trusted forwarded-header configuration.

## 7. Authentication Bypass Paths

| Service group | Direct host port? | Bypasses Traefik controls? | Mitigation |
|---------------|-------------------|-----------------------------|------------|
| Stremio (via gluetun) | 11470, 8080 | Yes | Install and verify host firewall rules |
| Jackett (via gluetun) | 9117 | Yes | Install and verify host firewall rules |
| Homepage, Portainer, AdGuard, wg-easy, Komga, Doku | Yes | Not applicable; these are direct host services | Install and verify host firewall rules |
| Comet, Fava, Nextcloud | No | No direct host-port bypass | Traefik auth and/or allowlist |

The firewall helper must be explicitly installed on the host. This report does not assert that the rules are currently active or persistent.
