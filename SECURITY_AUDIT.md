# Security Audit Report — Homelab


_Generated: 2026-07-25_
_Approach: Manual configuration review of `docker-compose.*.yml` files + Traefik labels_

---

## 1. Services Exposed via Traefik

| # | Service | Router | Host / Rule | Exposure Class | Authentication | Middlewares | Risk |
|---|---------|--------|-------------|----------------|----------------|-------------|------|
| 1 | **Traefik Dashboard** | `api` | `DOMAIN` + `/dashboard` or `/api` | Public-internet | Basic Auth | `crowdsec,ratelimit,sec-headers,auth` | Medium — basic auth only, no IP allowlist |
| 2 | **whoami** (test) | `whoami` | `DOMAIN` + `/whoami` | Public-internet | Basic Auth | `crowdsec,ratelimit,sec-headers,auth` | Low — test service |
| 3 | **Stremio Web UI** | `stremio-web` | `STREMIO_DOMAIN` | Public-internet | **None** | `stremio-headers` only | **High — no auth** |
| 4 | **Stremio Streaming API** | `stremio-api` | `STREAMING_DOMAIN` | Public-internet | **None** | `stremio-headers` only | **High — no auth** |
| 5 | **Comet (Jackett addon)** | `comet` | `STREMIO_JACKETT_DOMAIN` | Public-internet | **None** | **None** | **Critical — fully exposed** |
| 6 | **Fava (Beancount)** | `fava` | `FAVA_DOMAIN` | Public-internet (restricted) | Basic Auth + IP Allowlist (192.168.0.0/16, 10.8.0.0/24) | `fava-local-only,auth,sec-headers,crowdsec` | Low — well protected |

## 2. Services Published Directly on Host (bypass Traefik)

| # | Service | Port(s) | Exposure Class | Auth | Risk |
|---|---------|---------|----------------|------|------|
| 1 | **Homepage** | 3005 | LAN-only | None (dashboard links) | Low — no Traefik labels, LAN-only |
| 2 | **Portainer** | 9000 | LAN-only | None (Portainer login) | High — direct Docker socket access; LAN firewall required |
| 3 | **AdGuard Home** | 53, 3001 (setup), 3002 (dashboard) | LAN-only | None (setup wizard disposable) | Medium — 3001 should be removed after setup |
| 4 | **wg-easy Admin UI** | 51821 | LAN-only | Web UI password (PASSWORD_HASH) | Medium — no LAN IP restriction in compose |
| 5 | **WireGuard VPN** | 51820/udp | Public (VPN tunnel) | WireGuard keys | Low — intended exposure |
| 6 | **Komga** | 8081 | LAN-only | Komga login | Medium — media server should use Komga auth |
| 7 | **Doku** | 9090 | LAN-only | None | Medium — Docker socket read-only mount |
| 8 | **Jackett** (via gluetun) | 9117 | LAN-only (via gluetun port publish) | Jackett login (optional) | High — port published on host, no Traefik auth |
| 9 | **Stremio** (via gluetun) | 11470, 8080 | LAN-only (via gluetun port publish) | None | High — ports published on host, bypass Traefik |
| 10 | **FlareSolverr** | 8191 (commented out) | — | None | Low — disabled |

## 3. Exposure Classification Summary

| Exposure Class | Count | Services |
|----------------|-------|----------|
| Public-internet (Traefik) | 6 | Dashboard, whoami, stremio-web, stremio-api, comet, fava |
| LAN-only (host ports) | 8 | homepage, portainer, adguard, wg-easy, komga, doku, jackett, stremio |
| VPN tunnel (WireGuard) | 1 | WireGuard itself (51820/udp) |

## 4. Key Finding Severity Matrix

| Severity | Count | Findings |
|----------|-------|----------|
| Critical | 1 | Comet exposed with **zero** middleware protection |
| High | 4 | Stremio Web UI (no auth), Stremio API (no auth), Portainer (direct socket, no firewall), Jackett/Stremio host ports |
| Medium | 4 | Traefik dashboard (no IP allowlist), AdGuard 3001, wg-easy (no LAN IP restriction), Komga/Doku direct ports |
| Low | 2 | whoami exposed, FlareSolverr disabled |

## 5. Remediation Notes

### 5.1 Critical
- **C1: Comet router has no middlewares** → Add `traefik.http.routers.comet.middlewares=crowdsec,ratelimit,sec-headers` at minimum. Since Comet is a backend indexer API, consider adding `auth` with a shared API token or restrict via `ipallowlist` to Stremio/VPN ranges. If the Stremio app cannot pass credentials, restrict to `192.168.0.0/16,10.8.0.0/24`.

### 5.2 High
- **H1: Stremio Web UI & API have no authentication** → Add `auth` middleware to both routers. If the Stremio app cannot send Basic Auth, scope CORS (remove `accessControlAllowOriginList=*`) and consider `ipallowlist` limited to LAN/VPN. Alternatively, accept as risk since traffic exits via VPN-trained gluetun.
- **H2: Portainer mounts Docker socket directly, no firewall enforcement** → Add UFW/iptables rule to allow port 9000 only from LAN (192.168.0.0/16). Consider routing through socket-proxy with read-only + limited perms.
- **H3: Jackett (9117) and Stremio (11470/8080) published on host via gluetun** → Add firewall rules to restrict these ports to LAN. These are media-only services and should never be internet-facing.

### 5.3 Medium
- **M1: Traefik dashboard lacks IP allowlist** → Add `fava`-style `ipallowlist` middleware (192.168.0.0/16, 10.8.0.0/24) to the `api` router.
- **M2: AdGuard 3001 (setup wizard)** → Remove `\"3001:3000/tcp\"` from compose once initial setup is complete.
- **M3: wg-easy 51821** → Remove port mapping once setup complete, or add firewall rule to restrict to LAN.
- **M4: `forwardedheaders.trustedips` too broad (T2 from SECURITY.md)** → Narrow to specific Docker bridge subnet.

### 5.4 Low
- **L1: whoami exposed publicly** → Could be removed from compose or restricted to LAN/VPN; it's a test service.

## 6. Action Plan (Prioritized)

1. **Immediate (do now):** Add middlewares to Comet router (C1)
2. **Immediate:** Restrict host ports 9117/11470/8080 to LAN via firewall (H3)
3. **This week:** Add `auth` to Stremio routers or accept documented risk (H1)
4. **This week:** Remove AdGuard 3001 and wg-easy 51821 port mappings (M2/M3)
5. **This month:** Add IP allowlist to Traefik dashboard (M1)
6. **This month:** Narrow `forwardedheaders.trustedips` (M4)

## 7. Access Control Evaluation

### 7.1 Centralized Authentication Assessment

The stack already centralizes authentication at the Traefik edge via the shared `auth` (Basic Auth) middleware defined in `docker-compose.proxy.yml`. All protected routers (`api`, `whoami`, `fava`, and now `stremio-web`, `stremio-api`, `comet`) reference the same `auth` middleware, pulling credentials from `TRAEFIK_BASIC_AUTH_USERS` in `.env`.

**Evaluated alternatives:**

| Option | Pros | Cons | Verdict |
|--------|------|------|---------|
| **Keep Traefik Basic Auth middleware** (current) | Zero new services; single credential set; no new secrets; no new attack surface | No 2FA/SSO; single shared credential; no per-service authorization | ✅ Recommended for this stack size (6 exposed routers, single-operator) |
| **Authelia / Authentik (forward-auth)** | SSO, 2FA, per-user policy, audit log | Requires new service + DB, new secrets (`.env` additions), `forwardedheaders` nuance, significant config effort | ⚠️ Revisit when >1 user or 2FA requirement emerges |
| **OAuth2 Proxy (OIDC)** | Standard OIDC, familiar | Needs an IdP upstream (Google/GitHub/Keycloak) — adds external dependency for a homelab | ⚠️ Not worth the external dependency |

**Recommendation:** Retain the existing Traefik `auth` Basic Auth middleware as the centralized authentication point. It already satisfies \"centralize authentication mechanisms where possible\" — every Traefik-exposed service authenticates through the same middleware before reaching the backend.

### 7.2 Redirect / Challenge Behavior (Requirement: Centralized Access Control)

With Basic Auth middleware, unauthenticated requests to a protected router receive an HTTP `401` with a `WWW-Authenticate: Basic realm=\"...\"` header. The browser presents the login prompt; after success, it automatically re-issues the request with credentials to the **originally requested URL**. This matches the \"returned to the originally requested service\" behavior.

Services already enforcing this as of this audit:
- Traefik dashboard (`api`) — `auth` in middleware chain
- whoami — `auth` in middleware chain
- Fava — `fava-local-only,auth,sec-headers,crowdsec`
- **NEW:** Stremio Web UI — `crowdsec,ratelimit,sec-headers,auth,stremio-headers`
- **NEW:** Stremio API — `crowdsec,ratelimit,sec-headers,auth,stremio-headers`
- **NEW:** Comet — `crowdsec,ratelimit,sec-headers,auth`

### 7.3 Bypass Verification (Requirement: Hardening Homepage Access)

Verified direct-access bypass vectors:

| Service | Has host-published port? | Can bypass Traefik auth? | Mitigation |
|---------|--------------------------|--------------------------|------------|
| Stremio (via gluetun) | ✅ 11470, 8080 | ⚠️ **Yes** — host port directly reaches backend, skipping Traefik | Firewall to LAN (H3); these are media services |
| Jackett (via gluetun) | ✅ 9117 | ⚠️ **Yes** — host port directly reaches backend | Firewall to LAN (H3) |
| Comet | ❌ proxy network only | ✅ No | — |
| Fava | ❌ proxy network only | ✅ No | — |
| Homepage / Portainer / AdGuard / wg-easy / Komga / Doku | ✅ host ports | ⚠️ No auth on some (Homepage, Doku, wg-easy) — but LAN-only by design (no Traefik labels) | Host firewall must restrict 3005, 9000, 3001/3002, 51821, 8081, 9090 to LAN |

**Conclusion:** Traefik-layer auth cannot be bypassed for proxy-network-only services. The gluetun-published ports (11470, 8080, 9117) and LAN-only host ports are the remaining bypass surface — already tracked as H1/H3 in §5.2 above and N1 in `SECURITY.md`.
