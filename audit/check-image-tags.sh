#!/usr/bin/env bash
# check-image-tags.sh — Audit image tag hygiene across the homelab
#
# Reports which images use :latest or an unpinned reference, and whether each
# image is present locally.
#
# Usage: ./check-image-tags.sh [--json]

set -euo pipefail

# Single source of truth for the image list (derived from the split compose
# files at runtime, so it can't drift from the stack).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$REPO_ROOT"
source "$SCRIPT_DIR/lib-images.sh"
mapfile -t IMAGES < <(derive_images)

OUTPUT_JSON=false
[[ "${1:-}" == "--json" ]] && OUTPUT_JSON=true

if [[ "$OUTPUT_JSON" != true ]]; then
  echo "=== Image Tag Hygiene Audit — $(date +%Y-%m-%d) ==="
  echo ""
fi

PINNED=()
UNPINNED=()
JSON_ROWS=()

for image in "${IMAGES[@]}"; do
  # Only a colon in the final path component introduces an image tag.
  reference="${image##*/}"
  if [[ "$image" == *@* ]]; then
    PINNED+=("$image")
    tag_status="pinned"
    status="✅ PINNED"
  elif [[ "$reference" == *:* && "${reference##*:}" != "latest" ]]; then
    PINNED+=("$image")
    tag_status="pinned"
    status="✅ PINNED"
  else
    UNPINNED+=("$image")
    tag_status="unpinned"
    status="⚠️  UNPINNED"
  fi

  if local_id=$(docker image inspect "$image" --format='{{.ID}}' 2>/dev/null); then
    :
  else
    local_id=""
  fi

  if [[ "$OUTPUT_JSON" == true ]]; then
    JSON_ROWS+=( "$image"$'\t'"$tag_status"$'\t'"$local_id" )
  elif [[ -n "$local_id" ]]; then
    printf "  %-50s %-14s local=%s\n" "$image" "$status" "${local_id:0:12}"
  else
    printf "  %-50s %-14s (not pulled locally)\n" "$image" "$status"
  fi
done

if [[ "$OUTPUT_JSON" == true ]]; then
  printf '%s\n' "${JSON_ROWS[@]}" | python3 -c '
import json, sys

images = []
for row in sys.stdin:
    image, tag_status, local_id = row.rstrip("\n").split("\t", 2)
    images.append({
        "image": image,
        "tag_status": tag_status,
        "local_image_id": local_id or None,
    })

print(json.dumps({
    "images": images,
    "pinned_count": sum(i["tag_status"] == "pinned" for i in images),
    "unpinned_count": sum(i["tag_status"] == "unpinned" for i in images),
}, indent=2))
'
  exit 0
fi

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
