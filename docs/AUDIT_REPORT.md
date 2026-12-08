# Security Audit Report — Homelab

_Generated: 2026-08-02_
_Audit suite: `audit/run-all.sh`_

---

## Executive Summary

This report consolidates findings from a comprehensive security audit of the homelab Docker Compose stack. The audit covers five tracks: CVE scanning, configuration hardening, VPN/ISP leak verification, runtime security testing, and network exposure mapping.

### Scorecard

| Track | Status | Critical | High | Medium | Low |
|-------|--------|----------|------|--------|-----|
| A — CVE Scanning | ⏳ Pending first run | — | — | — | — |
| B — Config Hardening | ⚠️ 11 open findings | — | 2 | 7 | 2 |
| C — VPN Privacy | ⏳ Pending (stack must be running) | — | — | — | — |
| D — Runtime Security | ⏳ Pending (stack must be running) | — | — | — | — |
| E — Network Exposure | ⏳ Pending (stack must be running) | — | — | — | — |

### Top 3 Immediate Actions

1. **Run `./audit/cve-scan.sh`** — no CVE scan has ever been executed against these images
2. **Firewall gluetun ports to LAN** — ports 11470, 9117, 8080 published on host bypass Traefik auth
3. **Narrow `forwardedheaders.trustedips`** — all RFC1918 ranges trusted, allowing X-Forwarded-For spoofing

---

## Track A — CVE Scanning

**Status: PENDING FIRST RUN**

The `scan-vulnerabilities.sh` script exists but has never been executed. A first scan is needed to:

- Establish a baseline of known vulnerabilities across all 17 images
- Populate `docs/SECURITY_CVE_TRACKER.md` with actual CVE data
- Identify images needing immediate patching

**To run:** `./audit/cve-scan.sh --update-db`

### Image Tag Hygiene

| Status | Count | Images |
|--------|-------|--------|
| Pinned | 6 | `traefik:v3.6`, `tecnativa/docker-socket-proxy`, `crowdsecurity/crowdsec`, `traefik/whoami`, `linuxserver/duckdns`, `ghcr.io/wg-easy/wg-easy` |
| Unpinned | 11 | `gluetun:latest`, `flaresolverr:latest`, `jackett:latest`, `comet:latest`, `komga:latest`, `adguardhome`, `homepage:latest`, `portainer-ce:latest`, `doku:latest`, `fava`, `python:3.11-slim` |

---

## Track B — Config Hardening

### Open Findings from SECURITY.md

| ID | Severity | Finding | Recommendation |
|----|----------|---------|----------------|
| **C1** | **High** | Portainer mounts `/var/run/docker.sock` directly (RW) | Route through socket-proxy or firewall port 9000 to LAN |
| **N1** | **High** | Gluetun host ports (11470, 9117, 8080) bypass Traefik auth | Add iptables rules restricting to LAN |
| **N3** | Medium | wg-easy admin UI on port 51821 | Remove port mapping post-setup |
| **N4** | Medium | AdGuard setup wizard on port 3001 | Remove port mapping post-setup |
| **N5** | Medium | Traefik dashboard lacks IP allowlist | Add `ipallowlist` middleware to api router |
| **T2** | Medium | `forwardedheaders.trustedips` covers all RFC1918 | Narrow to Docker bridge subnet only |
| **T3** | Medium | CORS wildcard (`accessControlAllowOriginList=*`) | Scope to specific Stremio origins |
| **T4** | Medium | `NO_CORS: 1` in Stremio container | Remove once CORS is properly scoped |
| **H1** | Medium | Price fetcher runs as root | Add `user: "1000:1000"` to service definition |
| **H2** | Low | 11 images use `:latest` tags | Pin to specific versions after CVE scan |
| **C5** | Pending | Baobab re-enable checklist | Complete checklist before uncommenting service |

### Remediation Script

`./audit/harden-config.sh` provides an interactive guide with `--dry-run` and `--apply` modes for each finding.

---

## Track C — VPN Privacy / ISP Leak Verification

**Status: PENDING (requires running stack with gluetun healthy)**

### What's at Stake

The following services route ALL traffic through the Gluetun VPN tunnel via `network_mode: service:gluetun`:

- `stremio-server` — media streaming
- `jackett` — torrent indexer aggregator
- `flaresolverr` — Cloudflare bypass (disabled)
- `comet` — Stremio addon connecting to Jackett

If the VPN leaks, your ISP can see:
- Which torrent indexers you query
- Which media you stream
- DNS queries for torrent sites
- The real source/destination IPs of media traffic

### Leak Vectors Tested

| Vector | Test Script | What it Verifies |
|--------|------------|------------------|
| **Kill switch** | `test-vpn-killswitch.sh` | When VPN drops, containers lose ALL internet (no fallback to ISP) |
| **DNS leak** | `test-dns-leak.sh` | DNS queries go through VPN DNS, not ISP/AdGuard Home |
| **Traffic egress** | `test-traffic-egress.sh` | No packets escape physical NIC outside tun0 |
| **IPv6 leak** | `test-ipv6-leak.sh` | IPv6 disabled or routed through tunnel |
| **Firewall rules** | `audit-gluetun-firewall.sh` | iptables enforces kill switch, no ACCEPT-before-DROP |
| **VPN IP** | `verify-vpn-ip.sh` | Egress IP is Windscribe, not home ISP |

### Gluetun Configuration Review

From `docker-compose.vpn.yml`:

- ✅ `FIREWALL_OUTBOUND_SUBNETS: 127.0.0.1/32,172.16.0.0/12,192.168.0.0/16,239.255.255.250/32` — restricts non-VPN outbound to LAN/Docker only
- ✅ `FIREWALL_INPUT_PORTS: 11470,8080,9117,3000,8191` — only expected service ports
- ✅ `GLUETUN_FAMILY: ipv4` — IPv6 disabled, no IPv6 bypass possible
- ⚠️ `qmcgaw/gluetun:latest` — unpinned tag, updates could change firewall behavior

---

## Track D — Runtime Security Testing

**Status: PENDING (requires running stack)**

### Tests

| Test | What it Verifies |
|------|-----------------|
| **Security headers** | HSTS, X-Frame-Options, X-Content-Type-Options on all endpoints |
| **Auth verification** | All 6 Traefik routers return 401 without credentials |
| **IP spoofing** | X-Forwarded-For spoofing doesn't bypass Fava's IP allowlist |
| **Rate limiting** | Burst >50 req/s triggers 429 responses |
| **CrowdSec detection** | Attack patterns (SQLi, path traversal, Log4Shell) trigger bans |

### Known Architecture

| Router | Auth | IP Allowlist | Middlewares |
|--------|------|-------------|-------------|
| Traefik Dashboard | ✅ Basic Auth | ❌ None | crowdsec,ratelimit,sec-headers,auth |
| whoami | ✅ Basic Auth | ❌ | crowdsec,ratelimit,sec-headers,auth |
| Stremio Web UI | ✅ Basic Auth | ❌ | crowdsec,ratelimit,sec-headers,auth,stremio-headers |
| Stremio API | ✅ Basic Auth | ❌ | crowdsec,ratelimit,sec-headers,auth,stremio-headers |
| Comet | ✅ Basic Auth | ❌ | crowdsec,ratelimit,sec-headers,auth |
| Fava | ✅ Basic Auth | ✅ 192.168.0.0/16, 10.8.0.0/24 | fava-local-only,auth,sec-headers,crowdsec |

---

## Track E — Network Exposure

**Status: PENDING (requires running stack; external scan needs off-LAN machine)**

### Expected Exposure Map

| Port | Service | WAN | LAN | Notes |
|------|---------|-----|-----|-------|
| 80/tcp | Traefik HTTP | ✅ Open | ✅ | Redirects to 443 |
| 443/tcp | Traefik HTTPS | ✅ Open | ✅ | TLS + auth |
| 51820/udp | WireGuard | ✅ Open | ✅ | VPN tunnel |
| 53 | AdGuard DNS | ❌ Blocked | ✅ | DNS server |
| 3002 | AdGuard Dashboard | ❌ Blocked | ✅ | Admin UI |
| 3005 | Homepage | ❌ Blocked | ✅ | Dashboard |
| 9000 | Portainer | ❌ Blocked | ✅ | ⚠️ Direct Docker socket |
| 51821 | WireGuard Admin | ❌ Blocked | ✅ | Should be removed post-setup |
| 9117 | Jackett (via gluetun) | ❌ Blocked | ⚠️ Open | Bypasses Traefik auth |
| 11470 | Stremio (via gluetun) | ❌ Blocked | ⚠️ Open | Bypasses Traefik auth |
| 8080 | Stremio Addon (via gluetun) | ❌ Blocked | ⚠️ Open | Bypasses Traefik auth |

---

## Remediation Roadmap

### Week 1 (Critical + High)

- [ ] Run first CVE scan: `./audit/cve-scan.sh --update-db`
- [ ] Patch any CRITICAL CVEs found
- [ ] Add iptables rules to firewall gluetun ports (11470, 9117, 8080) to LAN: `./audit/check-gluetun-ports.sh`
- [ ] Verify kill switch with `./audit/test-vpn-killswitch.sh`

### Week 2-4 (Medium)

- [ ] Narrow `forwardedheaders.trustedips` → `./audit/harden-config.sh --apply --step trustedips`
- [ ] Add IP allowlist to Traefik dashboard → `./audit/harden-config.sh --apply --step traefik-ipallowlist`
- [ ] Scope CORS origins → `./audit/harden-config.sh --apply --step cors`
- [ ] Price fetcher non-root → `./audit/harden-config.sh --apply --step price-fetcher`
- [ ] Remove AdGuard 3001 + wg-easy 51821 → `./audit/harden-config.sh --apply --step unused-ports`

### Ongoing

- [ ] Pin `:latest` image tags after verifying CVE status
- [ ] Weekly CVE scan (cron)
- [ ] Daily VPN IP verification (cron)
- [ ] Review `SECURITY.md` scorecard after each remediation cycle
