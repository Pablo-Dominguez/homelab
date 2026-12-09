# Security CVE Tracker — Homelab

_Last scan: 2026-08-02_
_Registry: updated by the periodic scan workflow (Section 4 below)_

---

## How to Use This Tracker

This file is the persistent record of known vulnerabilities in the homelab container images. It is **not** meant to be edited by hand for every scan — the scanner (`./audit/scan-vulnerabilities.sh`) writes the latest results to `vulnerabilities-report.txt`. When a scan surfaces a NEW high/critical CVE, add a row to the **CVE Register** below and follow the **Remediation Workflow** in Section 4.

---

## 1. CVE Register

| CVE ID | Severity | Affected Image | Affected Service | Detection Date | Status | Remediation / Notes |
|--------|----------|----------------|------------------|----------------|--------|---------------------|
| CVE-2026-40912 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | Auth bypass via StripPrefixRegex — upgraded to v3.6.19 |
| CVE-2026-32305 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | mTLS bypass — upgraded to v3.6.19 |
| CVE-2026-39858 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | Auth bypass via alias headers — upgraded to v3.6.19 |
| CVE-2026-35051 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | Auth bypass in ForwardAuth — upgraded to v3.6.19 |
| CVE-2026-48020 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | Auth bypass in StripPrefix — upgraded to v3.6.19 |
| CVE-2026-29054 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | Info disclosure via Connection header — upgraded to v3.6.19 |
| CVE-2026-26999 | HIGH | traefik:v3.6 (v3.6.8) | traefik | 2026-08-02 | ✅ Fixed | DoS via incomplete TLS handshake — upgraded to v3.6.19 |
| CVE-2026-44982 | HIGH | crowdsecurity/crowdsec (v1.7.6) | crowdsec | 2026-08-02 | ✅ Fixed | AppSec drops request body for chunked/HTTP-2 — upgraded to v1.7.8 |
| CVE-2025-68121 | CRITICAL | crowdsec, traefik (Go stdlib) | crowdsec, traefik | 2026-08-02 | ✅ Fixed | TLS cert validation bypass — both images upgraded |
| CVE-2026-33186 | CRITICAL | All Go images (gRPC-Go) | crowdsec, traefik | 2026-08-02 | ✅ Fixed | gRPC auth bypass — both images upgraded |
| CVE-2026-31789 | CRITICAL | All Alpine images (OpenSSL) | socket-proxy, crowdsec, traefik | 2026-08-02 | ✅ Fixed | OpenSSL heap buffer overflow — all three images upgraded |
| CVE-2026-41567 | HIGH | Moby/Docker Engine (in traefik) | traefik | 2026-08-02 | 🔵 Accepted | Docker Engine ACE via malicious image — affects Docker client embedded in Traefik; LAN-only Docker API access mitigates |
| CVE-2026-42306 | HIGH | Moby/Docker Engine (in traefik) | traefik | 2026-08-02 | 🔵 Accepted | Host file overwrite via race condition — same mitigation as CVE-2026-41567 |

---

## 2. Scan History

| Date | Scanner | Images Scanned | High | Critical | Report |
|------|---------|----------------|------|----------|--------|
| 2026-08-02 | trivy | 17 | 17 | 3 | `vulnerabilities-report.txt` |
| 2026-08-02 | — | — | — | — | **Remediated:** Traefik v3.6→v3.6.19, CrowdSec→v1.7.8, socket-proxy pinned to :1.28 |

---

## 3. Known-Pinned / Untracked Images

These images use `:latest` or are not pinned — they are higher-risk and the tracker should be re-evaluated after each scan:

| Image | Service | Notes |
|-------|---------|-------|
| `traefik:v3.6.19` | traefik | ✅ **Pinned 2026-08-02** — fixes 5 auth-bypass CVEs |
| `crowdsecurity/crowdsec:v1.7.8` | crowdsec | ✅ **Pinned 2026-08-02** — fixes CVE-2026-44982, CVE-2025-68121 |
| `tecnativa/docker-socket-proxy:v0.5.0` | socket-proxy | ✅ **Pinned 2026-08-02** — latest stable, newer Alpine base fixes OpenSSL CVE-2026-31789 |
| `qmcgaw/gluetun:latest` | gluetun | ⚠️ Still unpinned — VPN exit; updates frequently |
| `ghcr.io/flaresolverr/flaresolverr:latest` | flaresolverr | ⚠️ Disabled in compose (commented out) |
| `lscr.io/linuxserver/jackett:latest` | jackett | ⚠️ Still unpinned |
| `g0ldyy/comet:latest` | comet | ⚠️ Still unpinned |
| `gotson/komga:latest` | komga | ⚠️ Still unpinned |
| `adguard/adguardhome` | adguardhome | ⚠️ Still unpinned |
| `ghcr.io/gethomepage/homepage:latest` | homepage | ⚠️ Still unpinned |
| `portainer/portainer-ce:latest` | portainer | ⚠️ Still unpinned |
| `amerkurev/doku:latest` | doku | ⚠️ Still unpinned |
| `yegle/fava` | fava | ⚠️ Still unpinned |
| `python:3.11-slim` | price-fetcher | ✅ Pinned (versioned tag) |
| `ghcr.io/wg-easy/wg-easy` | wg-easy | ⚠️ Still unpinned |
| `linuxserver/duckdns` | duckdns | ⚠️ Still unpinned |
| `traefik/whoami` | whoami | ⚠️ Still unpinned — test service, low risk |

---

## 4. Remediation Workflow

This workflow applies whenever a scan (or manual review) surfaces a HIGH or CRITICAL CVE affecting a deployed image.

### 4.1 Notification
- The scan script writes `vulnerabilities-report.txt`; **the operator** is responsible for checking it on each run (periodic — recommend a cron entry, e.g., weekly).
- For critical findings, `docker scan`/Trivy output will flag them explicitly; treat these as **must-fix this week**.

### 4.2 Prioritization
1. **CRITICAL** → remediate within 7 days unless a mitigating control exists (e.g., service not reachable from internet).
2. **HIGH** → remediate within 30 days.
3. **LOW/MEDIUM** → track; remediate opportunistically (image upgrade pulls most fixes).

### 4.3 Fix Procedure
1. **Identify** the affected image/service and CVE.
2. **Upgrade** the image tag in the relevant `docker-compose.*.yml` (pin to a patched version if `:latest` was used).
3. **Rebuild/recreate** the container: `./scripts/start-homelab.sh` (or `docker compose up -d <service>`) — note `.env` must be decrypted first.
4. **Re-scan** the upgraded image with `./audit/scan-vulnerabilities.sh` (or `trivy image <new-tag>`).
5. **Update this tracker**: move the CVE row to **Resolved** with the date and new image tag.
6. **Close the loop**: if the image cannot be upgraded (e.g., upstream dead), record an **Accepted Risk** row with rationale.

### 4.4 Automatic Scheduling (recommended)

Add a **cron** entry (run weekly, e.g., Sunday 02:00):

```cron
0 2 * * 0 cd /home/<user>/Documents/homelab && ./audit/scan-vulnerabilities.sh >> /var/log/scan-vulnerabilities.log 2>&1
```

The script only does the scan and report generation — it does **not** auto-apply changes; the operator reviews the diff and applies the workflow above.

---

## 5. Accepted Risks (explicitly deferred)

| CVE/Issue | Severity | Image | Rationale | Reviewed On |
|-----------|----------|-------|-----------|-------------|
| _(none yet)_ | | | | |
"