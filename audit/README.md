# Homelab Security Audit

> Comprehensive security audit suite for the homelab Docker Compose stack.
> Covers CVE scanning, configuration hardening, VPN/ISP leak verification,
> runtime security testing, and network exposure mapping.

_Last updated: 2026-08-02_

---

## Quick Start

```bash
# Run the full audit (all 5 tracks)
./audit/run-all.sh

# Quick mode (skip CVE scan — faster)
./audit/run-all.sh --quick

# Run a single track
./audit/run-all.sh --track c    # VPN privacy only

# Apply config hardening fixes
./audit/run-all.sh --apply
```

## Prerequisites

- **Docker daemon running** — all tracks
- **Stack up with gluetun healthy** — Tracks C, D, E
- **Trivy installed** (or Docker-available) — Track A
- **git-crypt unlocked** — if you need `.env` values for domain-based tests
- **sudo access** — some tests need tcpdump/iptables (Track C)

---

## Audit Tracks

### Track A — CVE Scanning

Scans all 17 container images for known vulnerabilities.

| Script | Purpose |
|--------|---------|
| `cve-scan.sh` | Master: runs scan → parse → update tracker |
| `check-image-tags.sh` | Reports which images use `:latest` vs pinned versions |
| `parse-cve-results.sh` | Extracts structured CVE data from Trivy output |

**Dependencies:** Docker, Trivy, `../scan-vulnerabilities.sh`

```bash
./audit/cve-scan.sh                    # Full scan
./audit/check-image-tags.sh            # Just tag hygiene check
./audit/cve-scan.sh --update-db        # Update Trivy DB first
```

### Track B — Config Hardening

Addresses the 11 open findings from `SECURITY.md`. Runs in dry-run mode by default.

| Script | Purpose |
|--------|---------|
| `harden-config.sh` | Interactive hardening guide with `--dry-run` / `--apply` |
| `check-docker-socket-access.sh` | Audits Docker socket mount exposure |
| `check-gluetun-ports.sh` | Verifies gluetun ports are firewalled to LAN |

```bash
./audit/harden-config.sh               # Dry run — show what would change
./audit/harden-config.sh --apply       # Apply all fixes
./audit/harden-config.sh --apply --step cors  # Apply specific fix
./audit/check-docker-socket-access.sh  # Docker socket audit
./audit/check-gluetun-ports.sh         # Gluetun port check
```

### Track C — VPN Privacy / ISP Leak Verification 🔐

Verifies that all media/torrent traffic is hidden from your ISP. Services using `network_mode: service:gluetun`: stremio, jackett, flaresolverr. (`comet` runs on `proxy_network` and only queries Jackett via `gluetun:9117`; the torrents themselves are fetched by the Stremio server inside the VPN.)

| Script | Purpose |
|--------|---------|
| `vpn-privacy-audit.sh` | **Master** — runs all C.1–C.7 |
| `verify-vpn-ip.sh` | Check VPN egress IP differs from ISP IP |
| `audit-gluetun-firewall.sh` | Audit iptables rules inside gluetun |
| `test-ipv6-leak.sh` | Verify IPv6 doesn't bypass VPN |
| `test-dns-leak.sh` | Verify DNS goes through VPN, not ISP |
| `test-traffic-egress.sh` | tcpdump on physical interface to check for leaks |
| `test-vpn-killswitch.sh` | Pause gluetun → verify containers lose ALL internet |

```bash
./audit/vpn-privacy-audit.sh           # Full VPN privacy check
./audit/verify-vpn-ip.sh --watch       # Continuous IP monitoring
./audit/test-vpn-killswitch.sh         # Kill switch test (disruptive!)
```

### Track D — Runtime Security Testing

Tests active security controls on the running stack.

| Script | Purpose |
|--------|---------|
| `runtime-security-test.sh` | **Master** — runs D.1–D.5 |
| `test-security-headers.sh` | Verify HSTS, X-Frame-Options, etc. |
| `test-auth.sh` | Verify all routers require authentication |
| `test-ip-spoof.sh` | Test X-Forwarded-For spoofing bypass |
| `test-ratelimit.sh` | Verify rate limiting triggers 429 |
| `test-crowdsec-detection.sh` | Simulate attacks → verify CrowdSec bans |

```bash
./audit/runtime-security-test.sh       # Full runtime test
./audit/runtime-security-test.sh --with-creds user:pass  # Test auth
./audit/test-ip-spoof.sh fava.yourdomain.com  # IP spoof test
```

### Track E — Network Exposure Audit

Maps all exposed ports and verifies access control.

| Script | Purpose |
|--------|---------|
| `network-exposure-audit.sh` | **Master** — runs E.1–E.3 |
| `scan-internal-ports.sh` | Scan all host ports from LAN |
| `scan-external-ports.sh` | Instructions for WAN port scan |
| `audit-traefik-routers.sh` | Query Traefik API — verify middleware chains |

```bash
./audit/network-exposure-audit.sh      # Full network audit
./audit/scan-external-ports.sh <WAN_IP>  # External check (run off-LAN!)
```

---

## Output Files

| File | Purpose |
|------|---------|
| `../vulnerabilities-report.txt` | Latest CVE scan output (Track A) |
| `../SECURITY_CVE_TRACKER.md` | Persistent CVE register + scan history |
| `../SECURITY.md` | Overall security posture scorecard |
| `../SECURITY_AUDIT.md` | Detailed exposure analysis |
| `../VPN_PRIVACY_AUDIT.md` | Dedicated ISP privacy findings |

---

## Interpreting Results

### Track A (CVE Scan)

- **CRITICAL CVEs** → patch within 7 days
- **HIGH CVEs** → patch within 30 days
- **LOW/MEDIUM** → track, fix opportunistically

### Track B (Config Hardening)

- `--dry-run` shows what would change; `--apply` makes changes
- Some fixes require manual editing of compose files
- Re-run compose validation after changes: `docker compose config -q`

### Track C (VPN Privacy)

- **FAIL on kill switch** → VPN traffic could leak to ISP on tunnel drop
- **FAIL on DNS leak** → ISP can see which domains you access via torrent
- **FAIL on IPv6** → traffic may bypass VPN entirely

### Track D (Runtime)

- **FAIL on auth** → service is publicly accessible without credentials
- **FAIL on ip-spoof** → Fava's IP allowlist can be bypassed
- **FAIL on ratelimit** → brute-force protection missing

### Track E (Network)

- Any LAN-only port reachable from WAN → **critical** firewall gap
- Router missing auth middleware → service exposed without protection

---

## Remediation Workflow

1. Run `./audit/run-all.sh` to get baseline
2. Address CRITICAL findings immediately
3. Run `./audit/harden-config.sh --apply` for automated fixes
4. Re-run affected tracks to verify fixes
5. Update `SECURITY.md` scorecard
6. Schedule weekly: `./audit/cve-scan.sh` (Track A) + `./audit/verify-vpn-ip.sh` (Track C.7)

### Recommended cron

```cron
# Weekly CVE scan (Sunday 02:00)
0 2 * * 0 cd /home/user/Documents/projects/homelab && ./audit/cve-scan.sh >> /var/log/homelab-cve-scan.log 2>&1

# Daily VPN IP verification (06:00)
0 6 * * * cd /home/user/Documents/projects/homelab && ./audit/verify-vpn-ip.sh >> /var/log/homelab-vpn-check.log 2>&1
```
