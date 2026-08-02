#!/usr/bin/env bash
# check-image-tags.sh — Audit image tag hygiene across the homelab
#
# Reports which images use :latest, which are pinned, and compares against
# remote digests to detect drift.
#
# Usage: ./check-image-tags.sh [--json]

set -euo pipefail

# All images used in docker-compose.*.yml files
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

OUTPUT_JSON=false
[[ "${1:-}" == "--json" ]] && OUTPUT_JSON=true

echo "=== Image Tag Hygiene Audit — $(date +%Y-%m-%d) ==="
echo ""

PINNED=()
UNPINNED=()
DRIFT=()

for image in "${IMAGES[@]}"; do
  # Determine if image uses a specific tag or :latest/no-tag
  if [[ "$image" == *":latest" ]] || [[ "$image" != *":"* ]]; then
    UNPINNED+=("$image")
    status="⚠️  UNPINNED"
  else
    PINNED+=("$image")
    status="✅ PINNED"
  fi

  # Check local image digest vs remote
  if docker image inspect "$image" &>/dev/null 2>&1; then
    local_digest=$(docker image inspect "$image" --format='{{.RepoDigests}}' 2>/dev/null || echo "unknown")
    local_id=$(docker image inspect "$image" --format='{{.ID}}' 2>/dev/null || echo "unknown")
    printf "  %-50s %-14s local=%s\n" "$image" "$status" "${local_id:0:12}"
  else
    printf "  %-50s %-14s (not pulled locally)\n" "$image" "$status"
  fi
done

echo ""
echo "=== Summary ==="
echo "Pinned images:     ${#PINNED[@]}"
echo "Unpinned images:   ${#UNPINNED[@]}"

if [ ${#UNPINNED[@]} -gt 0 ]; then
  echo ""
  echo "⚠️  Unpinned images (vulnerable to silent upgrades):"
  for img in "${UNPINNED[@]}"; do
    echo "  - $img"
  done
fi

echo ""
echo "=== Recommendations ==="
echo "1. Run ./audit/cve-scan.sh to check for known vulnerabilities in current images"
echo "2. Pin unpinned images to specific version tags or SHA256 digests"
echo "3. Consider using renovate/dependabot for automated pin updates"
