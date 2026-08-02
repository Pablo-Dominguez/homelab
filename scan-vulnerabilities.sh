#!/usr/bin/env bash
# scan-vulnerabilities.sh — Periodic CVE scanner for homelab containers
#
# Usage:
#   ./scan-vulnerabilities.sh              # Scan all images
#   ./scan-vulnerabilities.sh --update     # Update Trivy DB first, then scan
#   ./scan-vulnerabilities.sh --json       # Output JSON (better for parsing)
#   ./scan-vulnerabilities.sh -s grype     # Use grype instead of trivy (default: trivy)
#
# Requires: docker, trivy (or grype)
# Writes:   vulnerabilities-report.txt (or .json), SECURITY_CVE_TRACKER.md

set -euo pipefail

REPORT="vulnerabilities-report.txt"
TRACKER="SECURITY_CVE_TRACKER.md"
DATE_TAG="$(date +%Y-%m-%d)"

# Images extracted from docker-compose.*.yml (host images only, skip custom build)
IMAGES=(
  "tecnativa/docker-socket-proxy"
  "traefik:v3.6"
  "crowdsecurity/crowdsec"
  "traefik/whoami"
  "linuxserver/duckdns"
  "ghcr.io/wg-easy/wg-easy"
  "qmcgaw/gluetun:latest"
  "ghcr.io/flaresolverr/flaresolverr:latest"
  "lscr.io/linuxserver/jackett:latest"
  "g0ldyy/comet:latest"
  "gotson/komga:latest"
  "adguard/adguardhome"
  "ghcr.io/gethomepage/homepage:latest"
  "portainer/portainer-ce:latest"
  "amerkurev/doku:latest"
  "yegle/fava"
  "python:3.11-slim"
)

SCANNER="${SCANNER:-trivy}"
OUTPUT_FORMAT="${OUTPUT_FORMAT:-table}"
UPDATE_DB=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update) UPDATE_DB=true ;;
    -s|--scanner) SCANNER="$2"; shift ;;
    --json) OUTPUT_FORMAT="json" ;;
    -o|--output) REPORT="$2"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

# Set report extension based on format
if [[ "$OUTPUT_FORMAT" == "json" ]]; then
  REPORT="${REPORT%.txt}"
  REPORT="${REPORT%.json}"
  REPORT="${REPORT}.json"
fi

echo "[*] CVE scan started: $DATE_TAG"
echo "[*] Scanner: $SCANNER"

if [[ "$SCANNER" == "trivy" ]]; then
  if [[ "$UPDATE_DB" == true ]]; then
    echo "[*] Updating Trivy vulnerability DB..."
    docker run --rm aquasec/trivy:latest image --download-db-only
  fi

  : > "$REPORT"
  echo "# Vulnerability Report — $DATE_TAG" | tee "$REPORT"
  echo "" | tee -a "$REPORT"

  for image in "${IMAGES[@]}"; do
    echo "[*] Scanning $image..."
    docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
      aquasec/trivy:latest image --no-progress --scanners vuln --severity HIGH,CRITICAL \
      --format "$OUTPUT_FORMAT" "$image" >> "$REPORT" 2>/dev/null || echo "Failed: $image" >> "$REPORT"
    echo "" >> "$REPORT"
  done

elif [[ "$SCANNER" == "grype" ]]; then
  : > "$REPORT"
  echo "# Vulnerability Report — $DATE_TAG" | tee "$REPORT"
  echo "" | tee -a "$REPORT"

  for image in "${IMAGES[@]}"; do
    echo "[*] Scanning $image..."
    docker run --rm -v /var/run/docker.sock:/var/run/docker.sock anchore/grype:latest \
      --only-fixed --fail-on high "$image" >> "$REPORT" 2>/dev/null || echo "Failed: $image" >> "$REPORT"
    echo "" >> "$REPORT"
  done
else
  echo "Unsupported scanner: $SCANNER" >&2; exit 1
fi

echo "[*] Scan complete. Report written to $REPORT"
echo "[*] Append findings to $TRACKER (see Remediation Workflow in that file)"
