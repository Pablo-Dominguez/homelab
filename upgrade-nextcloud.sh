#!/bin/bash
# upgrade-nextcloud.sh — stepwise major upgrade of the Nextcloud container.
# ---------------------------------------------------------------------------
# Nextcloud only supports upgrading ONE major version at a time (enforced by
# `$OC_VersionCanBeUpgradedFrom` in the server's version.php), so this script
# hops 30 -> 31 -> 32 -> 33 -> 34 -> 35 pulling each image tag in turn.
#
# The official image's entrypoint detects the version mismatch between the
# image and the code persisted in the `nextcloud-html` volume and runs
# `occ upgrade` automatically on startup; this script only drives the hops and
# waits for each migration to finish before starting the next one.
#
# Why this exists: the phone app (correctly) warns "The server has reached end
# of life, please upgrade!" because the server advertises `version.eol = true`
# in its capabilities endpoint. The web UI only shows that in Admin settings ->
# Overview. Upgrading to a supported major clears it.
# See: https://github.com/nextcloud/server/wiki/Maintenance-and-Release-Schedule
#
# Usage:
#   ./upgrade-nextcloud.sh [TARGET_MAJOR] [options]
#
# Options:
#   -y, --yes        Do not ask for confirmation
#       --no-backup  Skip the pre-upgrade PostgreSQL dump
#       --timeout N  Per-hop timeout in seconds (default: 1800)
#   -h, --help       Show this help
#
# Prerequisites:
#   * `.env` must be decrypted (`git-crypt unlock`): compose interpolates
#     DOMAIN and NEXTCLOUD_DB_PASSWORD from it.
#   * Docker needs sudo on this host, so the script primes sudo once and then
#     uses `sudo docker` for daemon calls. `docker compose config` is a
#     client-side operation and is run unprivileged so docker-compose.full.yml
#     is not left root-owned.
#   * Never edit docker-compose.full.yml by hand — this script regenerates it
#     from the split files at the end, exactly like start-homelab.sh does.
#   * The script never reads, copies or removes the Nextcloud data directory
#     (NEXTCLOUD_DATA_DIR); it only dumps the database. Set NEXTCLOUD_BACKUP_DIR
#     to relocate that dump (default: ./nextcloud-data/backup, created via sudo
#     when the root-owned nextcloud-data/ is not writable by this user).
# ---------------------------------------------------------------------------

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

NC_COMPOSE="docker-compose.nextcloud.yml"
FULL_COMPOSE="docker-compose.full.yml"
COMPOSE_FILES=(
  -f docker-compose.base.yml
  -f docker-compose.proxy.yml
  -f docker-compose.vpn.yml
  -f docker-compose.media.yml
  -f docker-compose.home.yml
  -f docker-compose.services.yml
  -f docker-compose.immich.yml
  -f docker-compose.nextcloud.yml
  -f docker-compose.homeassistant.yml
)

DEFAULT_TARGET_MAJOR=35
HOP_TIMEOUT=1800
ASSUME_YES=0
DO_BACKUP=1
TARGET_MAJOR=""

usage() {
  cat <<'EOF'
Usage: ./upgrade-nextcloud.sh [TARGET_MAJOR] [options]

Stepwise major upgrade of the Nextcloud container. Nextcloud only supports
upgrading ONE major version at a time, so the script hops
30 -> 31 -> 32 -> ... and waits for each migration to finish.

Arguments:
  TARGET_MAJOR      Major version to end on (default: 35)

Options:
  -y, --yes         Do not ask for confirmation
      --no-backup   Skip the pre-upgrade PostgreSQL dump
      --timeout N   Per-hop timeout in seconds (default: 1800)
  -h, --help        Show this help

Environment:
  NEXTCLOUD_BACKUP_DIR  Directory for the pre-upgrade DB dump
                        (default: ./nextcloud-data/backup)

Prerequisites:
  * .env must be decrypted (git-crypt unlock): compose interpolates DOMAIN and
    NEXTCLOUD_DB_PASSWORD from it.
  * Docker needs sudo on this host, so the script primes sudo once.
EOF
}

# ---------------------------------------------------------------------------
# 1. Arguments
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes)    ASSUME_YES=1 ;;
    --no-backup) DO_BACKUP=0 ;;
    --timeout)   shift; HOP_TIMEOUT="${1:-}" ;;
    -h|--help)   usage; exit 0 ;;
    -*)          echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [ -n "$TARGET_MAJOR" ]; then
        echo "ERROR: only one TARGET_MAJOR may be given (got '$TARGET_MAJOR' and '$1')." >&2
        exit 2
      fi
      TARGET_MAJOR="$1"
      ;;
  esac
  shift
done

TARGET_MAJOR="${TARGET_MAJOR:-$DEFAULT_TARGET_MAJOR}"
case "$TARGET_MAJOR" in
  ''|*[!0-9]*) echo "ERROR: TARGET_MAJOR must be a number, got '$TARGET_MAJOR'." >&2; exit 2 ;;
esac
case "$HOP_TIMEOUT" in
  ''|*[!0-9]*) echo "ERROR: --timeout must be a number of seconds." >&2; exit 2 ;;
esac

# ---------------------------------------------------------------------------
# 2. Preflight: .env must be decrypted (compose needs DOMAIN, DB password, ...)
# ---------------------------------------------------------------------------
if [ ! -f "$REPO_ROOT/.env" ]; then
  echo "ERROR: $REPO_ROOT/.env is missing." >&2
  echo "       compose interpolates DOMAIN / NEXTCLOUD_DB_PASSWORD from it." >&2
  exit 1
fi
if head -c 16 "$REPO_ROOT/.env" 2>/dev/null | grep -q 'GITCRYPT'; then
  echo "ERROR: .env is still git-crypt encrypted (ciphertext in the working tree)." >&2
  echo "       Run 'git-crypt unlock' first, then re-run this script." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 3. Preflight: Docker access (the user is not in the docker group here)
# ---------------------------------------------------------------------------
if docker info >/dev/null 2>&1; then
  DOCKER=(docker)
elif command -v sudo >/dev/null 2>&1; then
  echo "Docker needs sudo on this host; priming credentials..."
  if ! sudo -v; then
    echo "ERROR: 'sudo -v' failed." >&2
    exit 1
  fi
  DOCKER=(sudo docker)
else
  echo "ERROR: cannot talk to the Docker daemon (no socket access and no sudo)." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 4. Read the currently pinned major from the compose file
# ---------------------------------------------------------------------------
CURRENT_MAJOR="$(
  sed -n -E 's|^[[:space:]]*image:[[:space:]]*nextcloud:([0-9]+)-apache[[:space:]]*$|\1|p' "$NC_COMPOSE" | head -n1
)"
if [ -z "$CURRENT_MAJOR" ]; then
  echo "ERROR: could not find 'image: nextcloud:<major>-apache' in $NC_COMPOSE." >&2
  exit 1
fi

if [ "$TARGET_MAJOR" -lt "$CURRENT_MAJOR" ]; then
  echo "ERROR: refusing to downgrade ($CURRENT_MAJOR -> $TARGET_MAJOR); unsupported by Nextcloud." >&2
  exit 1
fi
if [ "$TARGET_MAJOR" -eq "$CURRENT_MAJOR" ]; then
  echo "Already pinned to Nextcloud $CURRENT_MAJOR — nothing to do."
  echo "Pass a higher TARGET_MAJOR, e.g.: ./upgrade-nextcloud.sh 35"
  exit 0
fi

# Nextcloud data dir — informational only: this script never reads or copies it.
NC_DATA_DIR="$(sed -n 's/^NEXTCLOUD_DATA_DIR=//p' "$REPO_ROOT/.env" 2>/dev/null | tail -n1 | tr -d '"\r')"
[ -n "$NC_DATA_DIR" ] || NC_DATA_DIR="/mnt/disk2/nextcloud (compose default)"

# Where the pre-upgrade PostgreSQL dump goes. `nextcloud-data/` is created by the
# postgres container, so it is typically root-owned and NOT writable by this
# user; override with NEXTCLOUD_BACKUP_DIR if the default cannot be made usable.
BACKUP_DIR="${NEXTCLOUD_BACKUP_DIR:-$REPO_ROOT/nextcloud-data/backup}"

# ---------------------------------------------------------------------------
# 5. Plan + confirmation
# ---------------------------------------------------------------------------
echo
echo "Nextcloud major upgrade plan"
echo "  current pin : nextcloud:${CURRENT_MAJOR}-apache"
echo "  target      : nextcloud:${TARGET_MAJOR}-apache"
printf '  hops        :'
for v in $(seq $((CURRENT_MAJOR + 1)) "$TARGET_MAJOR"); do printf ' %s' "$v"; done
echo
echo
echo "Supported majors today: 33 (until 2027-02), 34 (until 2027-06), 35 (until 2027-09)."
if [ "$TARGET_MAJOR" -lt 33 ]; then
  echo "WARNING: Nextcloud $TARGET_MAJOR is already end-of-life; consider a higher target." >&2
fi
echo
if [ "$DO_BACKUP" -eq 1 ]; then
  echo "A PostgreSQL dump will be written to $BACKUP_DIR (--no-backup to skip)."
else
  echo "Skipping the PostgreSQL dump (--no-backup)."
fi
echo "The file data in '$NC_DATA_DIR' is NOT read, copied or removed by this script."
echo "The upgrades are not reversible, so keep your own copy of that directory."
echo

if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Continue? [y/N] '
  read -r reply
  case "$reply" in
    y|Y|yes|YES) ;;
    *) echo "Aborted."; exit 0 ;;
  esac
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Rewrite `image: nextcloud:<major>-apache` in the Nextcloud compose file.
set_tag() {
  local major="$1"
  sed -i -E \
    "s|^([[:space:]]*image:[[:space:]]*nextcloud:)[0-9]+(-apache)[[:space:]]*\$|\1${major}\2|" \
    "$NC_COMPOSE"
  if ! grep -qE "^[[:space:]]*image:[[:space:]]*nextcloud:${major}-apache[[:space:]]*$" "$NC_COMPOSE"; then
    echo "ERROR: failed to set image tag nextcloud:${major}-apache in $NC_COMPOSE." >&2
    return 1
  fi
}

# --- occ access -----------------------------------------------------------
# NOTE: `docker exec` (unlike `docker compose exec`) has NO `-T` flag; passing
# it fails with "unknown shorthand flag: 'T'", which would look like "no output"
# if stderr were discarded. stderr is kept in OCC_ERR so failures are reported.
# The absolute occ path matches what the image's own entrypoint uses.
OCC_ERR_FILE="$(mktemp)"
SUDO_KEEPALIVE_PID=""
TMP_FULL=""
cleanup() {
  rm -f "$OCC_ERR_FILE"
  if [ -n "$TMP_FULL" ]; then
    rm -f "$TMP_FULL"
  fi
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT
OCC_ERR=""

# Docker needs sudo on this host, and five migrations can easily outlast the
# default 15-minute sudo timestamp. Refresh it in the background so a hop's
# polling never stalls on a password prompt in the middle of an upgrade.
if [ "${DOCKER[0]}" = "sudo" ]; then
  ( while true; do sleep 50; sudo -n -v 2>/dev/null || true; done ) &
  SUDO_KEEPALIVE_PID=$!
fi

occ_status() {
  local out
  OCC_ERR=""
  if out="$("${DOCKER[@]}" exec --user www-data nextcloud-app php /var/www/html/occ status 2>"$OCC_ERR_FILE")"; then
    printf '%s' "$out"
    return 0
  fi
  OCC_ERR="$(cat "$OCC_ERR_FILE" 2>/dev/null)"
  return 1
}

# Poll until the migration for `major` has finished.
# `occ status` is one of the few commands available during maintenance /
# needs-upgrade, so it is safe to call throughout.
wait_for_hop() {
  local major="$1"
  local deadline=$(( SECONDS + HOP_TIMEOUT ))
  local last="container not responding yet"
  echo "  waiting for the Nextcloud $major migration to finish (timeout ${HOP_TIMEOUT}s)..."
  local fails=0
  while (( SECONDS < deadline )); do
    local st version maintenance needs
    if st="$(occ_status)"; then
      fails=0
      version="$(printf '%s\n' "$st" | sed -n 's/^ *- versionstring: *\(.*\)$/\1/p' | head -n1)"
      maintenance="$(printf '%s\n' "$st" | sed -n 's/^ *- maintenance: *\(.*\)$/\1/p' | head -n1)"
      needs="$(printf '%s\n' "$st" | sed -n 's/^ *- needsDbUpgrade: *\(.*\)$/\1/p' | head -n1)"
      if [ "${version%%.*}" = "$major" ] && [ "$maintenance" = "false" ] && [ "$needs" = "false" ]; then
        echo "  OK: now running Nextcloud $version"
        return 0
      fi
      last="version=$version maintenance=$maintenance needsDbUpgrade=$needs"
    else
      fails=$(( fails + 1 ))
      last="occ status failed: ${OCC_ERR:-unknown error}"
      if [ "$fails" -ge 24 ]; then
        echo "ERROR: 'occ status' failed 24 times in a row - aborting early." >&2
        echo "       Last error: ${OCC_ERR:-unknown error}" >&2
        echo "       Reproduce with:" >&2
        echo "         ${DOCKER[*]} exec --user www-data nextcloud-app php /var/www/html/occ status" >&2
        return 1
      fi
    fi
    sleep 5
  done
  echo "ERROR: timed out waiting for Nextcloud $major (last: $last)" >&2
  echo "       The instance may be stuck in maintenance mode. Inspect:" >&2
  echo "         docker logs --tail 100 nextcloud-app" >&2
  echo "         docker exec --user www-data nextcloud-app php /var/www/html/occ upgrade" >&2
  echo "--- last 80 log lines from nextcloud-app ---" >&2
  "${DOCKER[@]}" logs --tail 80 nextcloud-app >&2 || true
  return 1
}

backup_db() {
  local dir="$BACKUP_DIR"
  local out="$dir/nextcloud-db-$(date +%Y%m%d-%H%M%S).sql"

  echo "== Dumping PostgreSQL database =="
  # `nextcloud-data/` is created by the postgres container and is normally
  # root-owned, so `mkdir` as the invoking user fails with "Permission denied".
  # Create it with sudo (then hand ownership back) before giving up.
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir" 2>/dev/null || true
  fi
  if [ ! -w "$dir" ] && [ "${DOCKER[0]}" = "sudo" ]; then
    echo "  '$dir' is not writable — creating it with sudo..."
    # Trailing `|| true`: without it, a failed sudo here would trip `set -e` and
    # abort before the actionable error message below is printed.
    sudo mkdir -p "$dir" && sudo chown "$(id -u):$(id -g)" "$dir" || true
  fi
  if [ ! -w "$dir" ]; then
    echo "ERROR: backup directory '$dir' is not writable." >&2
    echo "       Re-run with --no-backup if you already have a dump, or point" >&2
    echo "       NEXTCLOUD_BACKUP_DIR at a writable path." >&2
    return 1
  fi

  # Make sure the database container is up before dumping.
  "${DOCKER[@]}" compose "${COMPOSE_FILES[@]}" up -d nextcloud-postgres nextcloud-redis >/dev/null
  echo "  -> $out"
  if ! "${DOCKER[@]}" exec nextcloud-postgres pg_dump -U nextcloud -d nextcloud > "$out"; then
    echo "ERROR: pg_dump failed." >&2
    return 1
  fi
  if [ ! -s "$out" ]; then
    echo "ERROR: the database dump is empty." >&2
    return 1
  fi
  echo "  dump size: $(du -h "$out" | cut -f1)"
  echo "  restore with:"
  echo "    sudo docker exec -i nextcloud-postgres psql -U nextcloud -d nextcloud < $out"
  echo
}

# ---------------------------------------------------------------------------
# 6. Bring the current major to its latest patch release first
# ---------------------------------------------------------------------------
echo "== Step 0: ensure Nextcloud ${CURRENT_MAJOR} is on its latest patch release =="
"${DOCKER[@]}" compose "${COMPOSE_FILES[@]}" pull nextcloud-app
"${DOCKER[@]}" compose "${COMPOSE_FILES[@]}" up -d nextcloud-app

# Fail fast with the real error instead of waiting out HOP_TIMEOUT for a probe
# that can never succeed (e.g. a bad exec flag or a missing occ path).
if PREFLIGHT="$(occ_status)"; then
  echo "  occ reachable: $(printf '%s\n' "$PREFLIGHT" | sed -n 's/^ *- versionstring: *\(.*\)$/\1/p' | head -n1)"
else
  echo "ERROR: cannot run 'occ status' inside nextcloud-app." >&2
  echo "       ${OCC_ERR:-unknown error}" >&2
  echo "       Reproduce with:" >&2
  echo "         ${DOCKER[*]} exec --user www-data nextcloud-app php /var/www/html/occ status" >&2
  exit 1
fi

wait_for_hop "$CURRENT_MAJOR"

# ---------------------------------------------------------------------------
# 7. Back up the database (data files are the user's responsibility)
# ---------------------------------------------------------------------------
if [ "$DO_BACKUP" -eq 1 ]; then
  backup_db
fi

# ---------------------------------------------------------------------------
# 8. Hop through each major version
# ---------------------------------------------------------------------------
for v in $(seq $((CURRENT_MAJOR + 1)) "$TARGET_MAJOR"); do
  echo "== Upgrading Nextcloud $((v - 1)) -> $v =="
  set_tag "$v"
  echo "  pulling nextcloud:${v}-apache ..."
  "${DOCKER[@]}" compose "${COMPOSE_FILES[@]}" pull nextcloud-app
  echo "  recreating nextcloud-app (the entrypoint runs the migration)..."
  "${DOCKER[@]}" compose "${COMPOSE_FILES[@]}" up -d nextcloud-app
  wait_for_hop "$v"
  echo
done

# ---------------------------------------------------------------------------
# 9. Regenerate the merged compose file (as start-homelab.sh does)
# ---------------------------------------------------------------------------
echo "== Regenerating $FULL_COMPOSE =="
# Client-side only, so run it unprivileged (no daemon needed). Write to a
# sibling temp file first: a plain `> docker-compose.full.yml` fails if the
# existing file is root-owned (it was created by an earlier sudo run), which
# would abort the script *after* a successful upgrade.
TMP_FULL="$FULL_COMPOSE.tmp.$$"
docker compose "${COMPOSE_FILES[@]}" config --no-interpolate > "$TMP_FULL"
if [ -e "$FULL_COMPOSE" ] && [ ! -w "$FULL_COMPOSE" ]; then
  echo "  $FULL_COMPOSE is not writable (owned by $(stat -c %U "$FULL_COMPOSE")) — replacing with sudo..."
  sudo mv -f "$TMP_FULL" "$FULL_COMPOSE"
  sudo chown "$(id -u):$(id -g)" "$FULL_COMPOSE" 2>/dev/null || true
else
  mv -f "$TMP_FULL" "$FULL_COMPOSE"
fi
TMP_FULL=""

FINAL_VERSION=""
if FINAL_OUT="$(occ_status)"; then
  FINAL_VERSION="$(printf '%s\n' "$FINAL_OUT" | sed -n 's/^ *- versionstring: *\(.*\)$/\1/p' | head -n1)"
fi

echo
echo "Done: Nextcloud ${CURRENT_MAJOR} -> ${FINAL_VERSION:-$TARGET_MAJOR}."
echo
echo "Next steps:"
echo "  * Web UI: Admin settings -> Overview should no longer report an outdated/EOL version."
echo "  * Phone app: the 'reached end of life' alert disappears after it reconnects"
echo "    (force-stop it if the old state is cached)."
echo "  * If any app was disabled as incompatible, review it with:"
echo "      ${DOCKER[*]} exec --user www-data nextcloud-app php /var/www/html/occ app:list"
