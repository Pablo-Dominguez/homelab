#!/usr/bin/env bash
# scan-vulnerabilities.sh — Periodic CVE scanner for homelab containers
#
# Scans every registry image in the split docker-compose.*.yml files. The image
# list is derived at runtime (see audit/lib-images.sh), so it stays in sync with
# the stack instead of going stale.
#
# Usage:
#   ./audit/scan-vulnerabilities.sh                      # All images (trivy, table)
#   ./audit/scan-vulnerabilities.sh --update             # Update the scanner DB first
#   ./audit/scan-vulnerabilities.sh --json               # Single valid JSON document
#   ./audit/scan-vulnerabilities.sh -s grype             # Use grype instead of trivy
#   ./audit/scan-vulnerabilities.sh --severity CRITICAL,HIGH
#   ./audit/scan-vulnerabilities.sh --image my/custom:tag  # Scan an extra image
#
# Requires: docker, and the scanner image (trivy or grype) — pulled on demand.
# Writes:   vulnerabilities-report.txt (or .json), docs/SECURITY_CVE_TRACKER.md

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=audit/lib-images.sh
source "$REPO_ROOT/audit/lib-images.sh"

REPORT="vulnerabilities-report.txt"
TRACKER="docs/SECURITY_CVE_TRACKER.md"
DATE_TAG="$(date +%Y-%m-%d)"

SCANNER="${SCANNER:-trivy}"
OUTPUT_FORMAT="${OUTPUT_FORMAT:-table}"
SEVERITY="${SEVERITY:-HIGH,CRITICAL}"
UPDATE_DB=false
EXTRA_IMAGES=()
IGNORE_UNFIXED=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update) UPDATE_DB=true ;;
    -s|--scanner)
      # `${2:-}` + an explicit check: a bare `-s` as the last word would
      # otherwise die inside `set -u` with "unbound variable" and no hint.
      [[ -n "${2:-}" ]] || { echo "ERROR: $1 requires a value (try --help)." >&2; exit 2; }
      SCANNER="$2"; shift ;;
    --json) OUTPUT_FORMAT="json" ;;
    --severity)
      [[ -n "${2:-}" ]] || { echo "ERROR: $1 requires a value (try --help)." >&2; exit 2; }
      SEVERITY="$2"; shift ;;
    --image)
      [[ -n "${2:-}" ]] || { echo "ERROR: $1 requires a value (try --help)." >&2; exit 2; }
      EXTRA_IMAGES+=("$2"); shift ;;
    --ignore-unfixed) IGNORE_UNFIXED=true ;;
    -o|--output)
      [[ -n "${2:-}" ]] || { echo "ERROR: $1 requires a value (try --help)." >&2; exit 2; }
      REPORT="$2"; shift ;;
    -h|--help)
      cat <<'EOF'
Usage: ./audit/scan-vulnerabilities.sh [options]

  --update              Update the scanner's vulnerability DB before scanning.
  -s, --scanner NAME    trivy (default) or grype.
  --json                Emit a single valid JSON document (trivy: full report;
                        grype: a JSON array, one object per image).
  --severity LIST       Comma-separated severities for trivy (default HIGH,CRITICAL).
  --image REF           Additionally scan this image (repeatable).
  --ignore-unfixed      Only report CVEs that have a fix available (trivy).
  -o, --output PATH     Report path (default vulnerabilities-report.txt).
  -h, --help            Show this help.

Images are derived from the split docker-compose.*.yml files; locally built
images (build: stanza, e.g. stremio) are excluded automatically.
EOF
      exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 1 ;;
  esac
  shift
done

# Build the extra Trivy flags once (empty array is safe to expand under set -u).
TRIVY_EXTRA=()
if [[ "$IGNORE_UNFIXED" == true ]]; then
  TRIVY_EXTRA+=(--ignore-unfixed)
fi

# --- Derive the scan target list -------------------------------------------
mapfile -t SCAN_IMAGES < <(derive_images)
SCAN_IMAGES+=( "${EXTRA_IMAGES[@]}" )

# De-duplicate (extra images may overlap the derived list) while preserving order.
readarray -t SCAN_IMAGES < <(printf '%s\n' "${SCAN_IMAGES[@]}" | awk '!seen[$0]++')

if [[ ${#SCAN_IMAGES[@]} -eq 0 ]]; then
  echo "ERROR: no images found in: ${COMPOSE_FILES[*]}" >&2
  exit 1
fi

# Set report extension based on format
if [[ "$OUTPUT_FORMAT" == "json" ]]; then
  REPORT="${REPORT%.txt}"
  REPORT="${REPORT%.json}"
  REPORT="${REPORT}.json"
fi

case "$SCANNER" in
  trivy|grype) ;;
  *) echo "Unsupported scanner: $SCANNER" >&2; exit 2 ;;
esac

ERRLOG="${REPORT}.stderr.log"

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: cannot talk to the Docker daemon." >&2
  echo "       If you are not in the 'docker' group, re-run with sudo." >&2
  exit 1
fi

: > "$ERRLOG"

echo "[*] CVE scan started: $DATE_TAG"
echo "[*] Scanner: $SCANNER"
echo "[*] Images to scan: ${#SCAN_IMAGES[@]}"
for image in "${SCAN_IMAGES[@]}"; do
  echo "      - $image"
done

if [[ "$SCANNER" == "trivy" ]]; then
  if [[ "$UPDATE_DB" == true ]]; then
    echo "[*] Updating Trivy vulnerability DB..."
    docker run --rm -v trivy-cache:/root/.cache/trivy \
      aquasec/trivy:latest image --download-db-only >> "$ERRLOG" 2>&1
  fi

  echo "[*] Scanning with trivy (severity: $SEVERITY)..."
  if [[ "$OUTPUT_FORMAT" == "json" ]]; then
    # `trivy image` accepts a single IMAGE_NAME per invocation, so scan one
    # image at a time and merge the per-image documents into a single JSON
    # object whose .Results[] is the concatenation of every image's results
    # (the schema parse-cve-results.sh expects).
    TMPDIR_JSON="$(mktemp -d)"
    trap 'rm -rf "$TMPDIR_JSON"' EXIT
    image_index=0
    for image in "${SCAN_IMAGES[@]}"; do
      echo "[*] Scanning $image..."
      f="$TMPDIR_JSON/$image_index.json"
      if ! docker run --rm \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v trivy-cache:/root/.cache/trivy \
        aquasec/trivy:latest image \
        --cache-dir /root/.cache/trivy \
        --no-progress --scanners vuln --severity "$SEVERITY" \
        "${TRIVY_EXTRA[@]}" \
        --format json "$image" > "$f" 2>> "$ERRLOG"; then
        echo "ERROR: Trivy scan failed for $image; see $ERRLOG." >&2
        exit 1
      fi
      image_index=$((image_index + 1))
    done
    python3 - "$REPORT" "$TMPDIR_JSON" <<'PY' 2>> "$ERRLOG"
import json, os, sys
out, d = sys.argv[1], sys.argv[2]
results = []
for name in sorted(os.listdir(d), key=lambda value: int(value.removesuffix(".json"))):
    p = os.path.join(d, name)
    with open(p) as fh:
        doc = json.load(fh)
    # Trivy's Results[].Target is a sub-artifact ("Java", "usr/local/bin/traefik"),
    # not the image. Carry the image name (ArtifactName) alongside each result so
    # the parser can attribute findings to the correct image.
    image = doc.get("ArtifactName") or "unknown"
    for r in doc.get("Results") or []:
        r["ImageName"] = image
        results.append(r)
with open(out, "w") as fh:
    json.dump({"Results": results}, fh, indent=2)
PY
  else
    {
      echo "# Vulnerability Report — $DATE_TAG"
      echo ""
      echo "Scanned with: trivy (severity $SEVERITY)"
      echo ""
      for image in "${SCAN_IMAGES[@]}"; do
        echo "[*] Scanning $image..."
        if ! docker run --rm \
          -v /var/run/docker.sock:/var/run/docker.sock \
          -v trivy-cache:/root/.cache/trivy \
          aquasec/trivy:latest image \
          --cache-dir /root/.cache/trivy \
          --no-progress --scanners vuln --severity "$SEVERITY" \
          "${TRIVY_EXTRA[@]}" \
          --format table "$image" 2>> "$ERRLOG"; then
          echo "ERROR: Trivy scan failed for $image; see $ERRLOG." >&2
          exit 1
        fi
        echo ""
      done
    } > "$REPORT"
  fi

elif [[ "$SCANNER" == "grype" ]]; then
  if [[ "$UPDATE_DB" == true ]]; then
    echo "[*] Updating grype vulnerability DB..."
    docker run --rm -v grype-cache:/root/.cache/grype \
      anchore/grype:latest db update >> "$ERRLOG" 2>&1
  fi

  if [[ "$OUTPUT_FORMAT" == "json" ]]; then
    # grype scans one image per invocation; merge the per-image documents into
    # a single JSON array so the report is one valid JSON document.
    TMPDIR_JSON="$(mktemp -d)"
    trap 'rm -rf "$TMPDIR_JSON"' EXIT
    image_index=0
    for image in "${SCAN_IMAGES[@]}"; do
      echo "[*] Scanning $image..."
      f="$TMPDIR_JSON/$image_index.json"
      if ! docker run --rm \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v grype-cache:/root/.cache/grype \
        anchore/grype:latest -o json "$image" > "$f" 2>> "$ERRLOG"; then
        echo "ERROR: Grype scan failed for $image; see $ERRLOG." >&2
        exit 1
      fi
      image_index=$((image_index + 1))
    done
    python3 - "$REPORT" "$TMPDIR_JSON" <<'PY' 2>> "$ERRLOG"
import json, os, sys
out, d = sys.argv[1], sys.argv[2]
docs = []
for name in sorted(os.listdir(d), key=lambda value: int(value.removesuffix(".json"))):
    p = os.path.join(d, name)
    with open(p) as fh:
        docs.append(json.load(fh))
with open(out, "w") as fh:
    json.dump(docs, fh, indent=2)
PY
  else
    {
      echo "# Vulnerability Report — $DATE_TAG"
      echo ""
      echo "Scanned with: grype"
      echo ""
      for image in "${SCAN_IMAGES[@]}"; do
        echo "[*] Scanning $image..."
        if ! docker run --rm \
          -v /var/run/docker.sock:/var/run/docker.sock \
          -v grype-cache:/root/.cache/grype \
          anchore/grype:latest -o table "$image" 2>> "$ERRLOG"; then
          echo "ERROR: Grype scan failed for $image; see $ERRLOG." >&2
          exit 1
        fi
        echo ""
      done
    } > "$REPORT"
  fi
fi

if [[ ! -s "$REPORT" ]]; then
  echo "WARNING: report is empty — see $ERRLOG" >&2
fi

echo "[*] Scan complete. Report written to $REPORT"
echo "[*] Scanner stderr log: $ERRLOG"
echo "[*] Append findings to $TRACKER (see Remediation Workflow in that file)"
