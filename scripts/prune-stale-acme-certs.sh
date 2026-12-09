#!/bin/bash
# Remove expired certificates from Traefik's ACME store (traefik/acme.json).
#
# Traefik renews *every* certificate stored in acme.json, including ones that no
# router uses any more (pkg/provider/acme/provider.go: renewCertificates). A
# decommissioned DuckDNS name therefore fails ACME validation once a day and its
# certificate expires, but it stays in the store and is still served to LAN
# clients whose DNS rewrites resolve the old name to this host.
#
# This script stops traefik, rewrites acme.json without certificates whose
# notAfter is already in the past, and starts traefik again. Only expired (or
# unparseable) certificates are removed, never a live one. Traefik re-issues a
# certificate automatically if an active router still requests that name.
#
# Usage:
#   ./scripts/prune-stale-acme-certs.sh            # dry run, lists what would be removed
#   sudo ./scripts/prune-stale-acme-certs.sh --apply
#
# Backups are written outside the repository (${XDG_STATE_HOME:-$HOME/.local/state}
# /homelab/acme-backups) because a file such as traefik/acme.json.bak would not
# match the git-crypt attribute for traefik/acme.json and would be committed in
# plaintext.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Overridable for tests; defaults to the live store.
ACME_JSON="${ACME_JSON:-$REPO_ROOT/traefik/acme.json}"
APPLY=0
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)
      echo "ERROR: unknown option: $arg (try --help)" >&2
      exit 2 ;;
  esac
done

for tool in jq openssl base64 stat mktemp; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: required command '$tool' is not installed or not in PATH." >&2
    exit 1
  fi
done

if [ ! -f "$ACME_JSON" ]; then
  echo "ERROR: $ACME_JSON not found." >&2
  exit 1
fi
if [ ! -s "$ACME_JSON" ]; then
  echo "ERROR: $ACME_JSON is empty." >&2
  exit 1
fi
if ! jq -e '.letsencrypt.Certificates | type == "array"' "$ACME_JSON" >/dev/null 2>&1; then
  echo "ERROR: $ACME_JSON is not a Traefik ACME store (or is still git-crypt encrypted)." >&2
  echo "       Expected JSON with .letsencrypt.Certificates[]." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
CERT_PEM="$TMP_DIR/cert.pem"

# Prints "<status>\t<domain>\t<notAfter>" for every certificate in the store.
# status is valid, expired, or broken (unparseable/empty certificate).
scan_certs() {
  local count idx domain cert status not_after
  count="$(jq '.letsencrypt.Certificates | length' "$ACME_JSON")"
  for idx in $(seq 0 $((count - 1))); do
    domain="$(jq -r ".letsencrypt.Certificates[$idx].domain.main" "$ACME_JSON")"
    cert="$(jq -r ".letsencrypt.Certificates[$idx].certificate" "$ACME_JSON")"
    # Traefik v2.10+/v3 stores PEM as standard base64; accept raw PEM too.
    if [[ "$cert" == -----BEGIN* ]]; then
      printf '%s\n' "$cert" > "$CERT_PEM"
    else
      printf '%s\n' "$cert" | base64 -d > "$CERT_PEM" 2>/dev/null || true
    fi
    if [ -s "$CERT_PEM" ] && openssl x509 -in "$CERT_PEM" -noout -checkend 0 >/dev/null 2>&1; then
      status="valid"
      not_after="$(openssl x509 -in "$CERT_PEM" -noout -enddate | cut -d= -f2)"
    elif [ -s "$CERT_PEM" ] && openssl x509 -in "$CERT_PEM" -noout -subject >/dev/null 2>&1; then
      status="expired"
      not_after="$(openssl x509 -in "$CERT_PEM" -noout -enddate | cut -d= -f2)"
    else
      status="broken"
      not_after="-"
    fi
    printf '%s\t%s\t%s\n' "$status" "$domain" "$not_after"
  done
}

SCAN="$(scan_certs)"
STALE_DOMAINS=()
while IFS=$'\t' read -r status domain not_after; do
  [ -n "${domain:-}" ] || continue
  if [ "$status" != "valid" ]; then
    STALE_DOMAINS+=("$domain")
  fi
done <<< "$SCAN"

echo "Certificate store: $ACME_JSON"
printf '%-8s %-42s %s\n' "STATUS" "DOMAIN" "NOT AFTER"
while IFS=$'\t' read -r status domain not_after; do
  printf '%-8s %-42s %s\n' "$status" "$domain" "$not_after"
done <<< "$SCAN"
echo

if [ "${#STALE_DOMAINS[@]}" -eq 0 ]; then
  echo "Nothing to do: every stored certificate is still valid."
  rm -rf "$TMP_DIR"
  exit 0
fi

echo "Stale certificates (would be removed): ${STALE_DOMAINS[*]}"
if [ "$APPLY" -eq 0 ]; then
  echo
  echo "Dry run only. Re-run with --apply (and sudo, for Docker access) to prune."
  rm -rf "$TMP_DIR"
  exit 0
fi

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: cannot access the Docker daemon. Run this script with sudo." >&2
  rm -rf "$TMP_DIR"
  exit 1
fi
if ! docker inspect traefik >/dev/null 2>&1; then
  echo "ERROR: container 'traefik' not found." >&2
  rm -rf "$TMP_DIR"
  exit 1
fi

BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/homelab/acme-backups"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
BACKUP_FILE="$BACKUP_DIR/acme.json.$(date +%Y%m%d-%H%M%S)"
cp -p "$ACME_JSON" "$BACKUP_FILE"
chmod 600 "$BACKUP_FILE"
echo "Backup written to $BACKUP_FILE"

TRAEFIK_STOPPED=0
cleanup() {
  local rc=$?
  if [ "$TRAEFIK_STOPPED" -eq 1 ]; then
    echo "Restarting traefik..."
    if docker start traefik >/dev/null 2>&1; then
      TRAEFIK_STOPPED=0
    else
      echo "ERROR: could not restart traefik. Start it manually: docker start traefik" >&2
    fi
  fi
  rm -rf "$TMP_DIR"
  exit "$rc"
}
trap cleanup EXIT

if [ "$(docker inspect -f '{{.State.Running}}' traefik)" = "true" ]; then
  echo "Stopping traefik so the ACME store is not rewritten mid-edit..."
  docker stop traefik >/dev/null
  TRAEFIK_STOPPED=1
fi

STALE_JSON="$(printf '%s\n' "${STALE_DOMAINS[@]}" | jq -R . | jq -s .)"
NEW_TMP="$(mktemp "$(dirname "$ACME_JSON")/.acme.json.tmp.XXXXXX")"
chmod --reference="$ACME_JSON" "$NEW_TMP"
if [ "$(id -u)" -eq 0 ]; then
  chown --reference="$ACME_JSON" "$NEW_TMP"
fi

jq --indent 2 --argjson stale "$STALE_JSON" \
  '.letsencrypt.Certificates |= map(select(.domain.main as $d | $stale | index($d) | not))' \
  "$ACME_JSON" > "$NEW_TMP"

if ! jq -e . "$NEW_TMP" >/dev/null; then
  echo "ERROR: refusing to replace acme.json with invalid JSON; original untouched." >&2
  rm -f "$NEW_TMP"
  exit 1
fi
mv -f "$NEW_TMP" "$ACME_JSON"

echo "Removed ${#STALE_DOMAINS[@]} stale certificate(s)."
echo "Restarting traefik..."
docker start traefik >/dev/null
TRAEFIK_STOPPED=0

for _ in $(seq 1 30); do
  if [ "$(docker inspect -f '{{.State.Running}}' traefik 2>/dev/null)" = "true" ] \
     && timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/443' 2>/dev/null; then
    break
  fi
  sleep 1
done

echo
echo "Remaining certificates:"
scan_certs | while IFS=$'\t' read -r status domain not_after; do
  printf '%-8s %-42s %s\n' "$status" "$domain" "$not_after"
done

echo
echo "Done. Remove DNS rewrites/bookmarks for the pruned names so LAN clients"
echo "stop resolving them to this host: ${STALE_DOMAINS[*]}"
