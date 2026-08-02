# Security CVE Tracker — Homelab

_Last scan: pending first run of `./scan-vulnerabilities.sh`_
_Registry: updated by the periodic scan workflow (Section 4 below)_

---

## How to Use This Tracker

This file is the persistent record of known vulnerabilities in the homelab container images. It is **not** meant to be edited by hand for every scan — the scanner (`./scan-vulnerabilities.sh`) writes the latest results to `vulnerabilities-report.txt`. When a scan surfaces a NEW high/critical CVE, add a row to the **CVE Register** below and follow the **Remediation Workflow** in Section 4.

---

## 1. CVE Register

| CVE ID | Severity | Affected Image | Affected Service | Detection Date | Status | Remediation / Notes |
|--------|----------|----------------|------------------|----------------|--------|---------------------|
| _(none yet — first scan pending)_ | | | | | | |

---

## 2. Scan History

| Date | Scanner | Images Scanned | High | Critical | Report |
|------|---------|----------------|------|----------|--------|
| _(pending)_ | trivy | 17 | — | — | `vulnerabilities-report.txt` |

---

## 3. Known-Pinned / Untracked Images

These images use `:latest` or are not pinned — they are higher-risk and the tracker should be re-evaluated after each scan:

| Image | Service | Notes |
|-------|---------|-------|
| `qmcgaw/gluetun:latest` | gluetun | VPN exit; updates frequently |
| `ghcr.io/flaresolverr/flaresolverr:latest` | flaresolverr | Disabled in compose (commented out) |
| `lscr.io/linuxserver/jackett:latest` | jackett | — |
| `g0ldyy/comet:latest` | comet | — |
| `gotson/komga:latest` | komga | — |
| `adguard/adguardhome` | adguardhome | — |
| `ghcr.io/gethomepage/homepage:latest` | homepage | — |
| `portainer/portainer-ce:latest` | portainer | — |
| `amerkurev/doku:latest` | doku | — |
| `yegle/fava` | fava | — |
| `python:3.11-slim` | price-fetcher | — |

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
3. **Rebuild/recreate** the container: `./start-homelab.sh` (or `docker compose up -d <service>`) — note `.env` must be decrypted first.
4. **Re-scan** the upgraded image with `./scan-vulnerabilities.sh` (or `trivy image <new-tag>`).
5. **Update this tracker**: move the CVE row to **Resolved** with the date and new image tag.
6. **Close the loop**: if the image cannot be upgraded (e.g., upstream dead), record an **Accepted Risk** row with rationale.

### 4.4 Automatic Scheduling (recommended)

Add a **cron** entry (run weekly, e.g., Sunday 02:00):

```cron
0 2 * * 0 cd /home/user/Documents/projects/homelab && ./scan-vulnerabilities.sh >> /var/log/scan-vulnerabilities.log 2>&1
```

The script only does the scan and report generation — it does **not** auto-apply changes; the operator reviews the diff and applies the workflow above.

---

## 5. Accepted Risks (explicitly deferred)

| CVE/Issue | Severity | Image | Rationale | Reviewed On |
|-----------|----------|-------|-----------|-------------|
| _(none yet)_ | | | | |
"