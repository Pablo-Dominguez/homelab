#!/bin/bash
# Script to start the full homelab setup
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# 0. Options
PULL_IMAGES=1   # fetch newer images from registries before starting
PRUNE_IMAGES=1  # remove dangling images left behind afterwards
for arg in "$@"; do
  case "$arg" in
    --no-pull)  PULL_IMAGES=0 ;;
    --no-prune) PRUNE_IMAGES=0 ;;
    -h|--help)
      cat <<'EOF'
Usage: ./start-homelab.sh [--no-pull] [--no-prune]

  --no-pull   Skip pulling images from registries (use images on disk only).
  --no-prune  Skip pruning dangling images after the stack starts.

Preflight checks verify required secrets/state files exist with private
permissions, data-drive mounts are present, the Nextcloud data root is owned
and writable/searchable by www-data (uid 33), the AdGuard conf/work trees are
owned by uid 1000 (its container runs as user, so AdGuard's own config
rewrites stay readable by git), and the baobab scan anchor (/srv/baobab) exists
on the home filesystem holding only the bind-mount targets Docker creates. The
script reports permission fixes; it does not chmod files.
EOF
      exit 0 ;;
    *)
      echo "ERROR: unknown option: $arg (try --help)" >&2
      exit 2 ;;
  esac
done

# 1. Define the list of compose files in order
COMPOSE_FILES=(
  -f docker-compose.base.yml
  -f docker-compose.proxy.yml
  -f docker-compose.vpn.yml
  -f docker-compose.media.yml
  -f docker-compose.home.yml
  -f docker-compose.services.yml
  -f docker-compose.immich.yml
  -f docker-compose.nextcloud.yml
)

# 2. Preflight: check required tools and Docker access before making changes.
for tool in docker find findmnt stat sed tail; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: required command '$tool' is not installed or not in PATH." >&2
    exit 1
  fi
done
if ! docker info >/dev/null 2>&1; then
  echo "ERROR: cannot access the Docker daemon." >&2
  echo "       Start Docker and ensure this user can run 'docker'." >&2
  exit 1
fi

# Read a single known, non-secret path value from .env without printing any
# other environment values. Compose uses its default when a value is unset or
# empty; this mirrors that behavior for the host-side mount preflight.
env_value() {
  local key="$1" value
  if [[ -v "$key" ]]; then
    value="${!key}"
  else
    value="$(sed -n "s/^${key}=//p" "$REPO_ROOT/.env" 2>/dev/null | tail -n 1)"
  fi
  value="${value%$'\r'}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  if [[ "$value" == \"*\" && "$value" == *\" ]]; then
    value="${value:1:${#value}-2}"
  elif [[ "$value" == \'*\' && "$value" == *\' ]]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s' "$value"
}

# These files are host-side secrets/state, not values to print or repair
# automatically. git-crypt protects repository contents but does not guarantee
# safe working-tree permissions after unlock or checkout.
check_private_file() {
  local path="$1" required_mode="$2" purpose mode
  purpose="$3"
  if [ ! -f "$path" ]; then
    echo "ERROR: required $purpose file '$path' is missing or is not a regular file." >&2
    exit 1
  fi
  if [ ! -s "$path" ]; then
    echo "ERROR: required $purpose file '$path' is empty." >&2
    exit 1
  fi
  mode="$(stat -c %a -- "$path")"
  if [ "$mode" != "$required_mode" ]; then
    echo "ERROR: $purpose file '$path' has mode $mode; expected $required_mode." >&2
    echo "       Correct it with: chmod $required_mode '$path'" >&2
    exit 1
  fi
}

# Same idea for directories that hold secrets or secret-bearing logs.
check_private_dir() {
  local path="$1" required_mode="$2" purpose="$3" mode
  if [ ! -d "$path" ]; then
    echo "ERROR: required $purpose directory '$path' is missing." >&2
    exit 1
  fi
  mode="$(stat -c %a -- "$path")"
  if [ "$mode" != "$required_mode" ]; then
    echo "ERROR: $purpose directory '$path' has mode $mode; expected $required_mode." >&2
    echo "       Correct it with: chmod $required_mode '$path'" >&2
    exit 1
  fi
}

if [ ! -f "$REPO_ROOT/.env" ]; then
  echo "ERROR: $REPO_ROOT/.env is missing; Compose needs it for required settings." >&2
  exit 1
fi
check_private_file "$REPO_ROOT/.env" 600 "environment/secrets"
check_private_file "$REPO_ROOT/traefik/acme.json" 600 "Traefik ACME account/certificate store"
check_private_file "$REPO_ROOT/windscribe.ovpn" 600 "OpenVPN configuration"
check_private_file "$REPO_ROOT/wireguard/wg0.json" 600 "WireGuard server/client state"
check_private_file "$REPO_ROOT/crowdsec/config/local_api_credentials.yaml" 600 "CrowdSec LAPI credentials"
check_private_dir "$REPO_ROOT/traefik/logs" 700 "Traefik access-log"

# Immich starts its Redis with --requirepass. Refuse to start without a
# password so it cannot silently come up unauthenticated.
if [ -z "$(env_value REDIS_PASSWORD)" ]; then
  echo "ERROR: REDIS_PASSWORD is not set in .env." >&2
  echo "       docker-compose.immich.yml starts immich-redis with auth on the" >&2
  echo "       internal backend-immich network. Add a strong value, e.g.:" >&2
  echo "         printf 'REDIS_PASSWORD=%s\\n' \"\$(openssl rand -base64 32)\" >> .env" >&2
  exit 1
fi

# 3. Preflight: the data drive must be a real mount before anything starts.
#    findmnt is used instead of `test -d` because an unmounted drive leaves an
#    empty directory on the root filesystem that `test -d` accepts happily —
#    containers would then write into the 122G root partition.
#    Writability is deliberately not asserted: the Immich container runs as
#    root (uid=0), and Immich's own System Integrity check reports folder
#    status at runtime.
DATA_MOUNT="/mnt/disk1"
IMMICH_UPLOAD_LOCATION="$(env_value IMMICH_UPLOAD_LOCATION)"
IMMICH_UPLOAD_LOCATION="${IMMICH_UPLOAD_LOCATION:-/mnt/disk1/immich}"
case "$IMMICH_UPLOAD_LOCATION" in
  /*) ;;
  *)
    echo "ERROR: IMMICH_UPLOAD_LOCATION must be an absolute host path." >&2
    exit 1
    ;;
esac

if ! findmnt --mountpoint "$DATA_MOUNT" >/dev/null 2>&1; then
  echo "ERROR: $DATA_MOUNT is not a mounted filesystem." >&2
  echo "       Refusing to start - containers would write to the root filesystem." >&2
  echo "       Try: sudo mount $DATA_MOUNT" >&2
  exit 1
fi

DATA_MOUNTPOINT="$(findmnt -n -o TARGET --mountpoint "$DATA_MOUNT")"
DATA_PATHS=(
  "$IMMICH_UPLOAD_LOCATION"        # Immich upload root
  "/mnt/disk1/external_libraries"  # Immich external libraries (read-only)
)
for path in "${DATA_PATHS[@]}"; do
  if [ ! -d "$path" ]; then
    echo "ERROR: $path does not exist. Create it after mounting $DATA_MOUNT." >&2
    exit 1
  fi
  if [ "$(findmnt -n -o TARGET --target "$path")" != "$DATA_MOUNTPOINT" ]; then
    echo "ERROR: $path is not on the mounted filesystem at $DATA_MOUNT." >&2
    exit 1
  fi
done

# 4. Nextcloud data directory. docker-compose.nextcloud.yml bind-mounts it at
#     /var/www/html/data and Apache runs there as www-data (uid 33). Nextcloud
#     cannot create its own data directory, and when it is missing/root-owned
#     the failure only shows up in the browser during the install wizard as
#     "Cannot create or write into the data directory /var/www/html/data".
#     Refuse to start instead, and never write into the root filesystem.
# Value must match .env, falling back to the default in the compose file.
NEXTCLOUD_DATA_DIR="$(env_value NEXTCLOUD_DATA_DIR)"
case "$NEXTCLOUD_DATA_DIR" in
  "") NEXTCLOUD_DATA_DIR="/mnt/disk2/nextcloud" ;;
  /*) ;;
  *)
    echo "ERROR: NEXTCLOUD_DATA_DIR must be an absolute host path." >&2
    exit 1
    ;;
esac

if [ ! -d "$NEXTCLOUD_DATA_DIR" ]; then
  echo "ERROR: Nextcloud data dir '$NEXTCLOUD_DATA_DIR' does not exist." >&2
  echo "       It comes from NEXTCLOUD_DATA_DIR in .env (compose default: /mnt/disk2/nextcloud)." >&2
  echo "       Nextcloud runs as www-data (uid 33) and cannot create it itself." >&2
  echo "       Either point NEXTCLOUD_DATA_DIR at the drive you actually use, or create it:" >&2
  echo "         sudo mkdir -p $NEXTCLOUD_DATA_DIR && sudo chown -R 33:33 $NEXTCLOUD_DATA_DIR" >&2
  exit 1
fi
NC_MOUNTPOINT="$(findmnt -n -o TARGET --target "$NEXTCLOUD_DATA_DIR")"
if [ "$NC_MOUNTPOINT" = "/" ]; then
  echo "ERROR: $NEXTCLOUD_DATA_DIR is on the root filesystem, not on a mounted data drive." >&2
  echo "       Mount the data drive, or point NEXTCLOUD_DATA_DIR in .env at a mounted drive." >&2
  exit 1
fi
NC_OWNER="$(stat -c %u -- "$NEXTCLOUD_DATA_DIR")"
NC_MODE="$(stat -c %a -- "$NEXTCLOUD_DATA_DIR")"
if [ "$NC_OWNER" != "33" ]; then
  echo "ERROR: $NEXTCLOUD_DATA_DIR is owned by uid $NC_OWNER, not www-data (33)." >&2
  echo "       Nextcloud would be unable to write there." >&2
  echo "       Try: sudo chown -R 33:33 $NEXTCLOUD_DATA_DIR" >&2
  exit 1
fi
if ! (( (8#$NC_MODE & 0700) == 0700 )); then
  echo "ERROR: $NEXTCLOUD_DATA_DIR (mode $NC_MODE) must grant www-data owner read, write, and search access." >&2
  echo "       Try: sudo chmod u+rwx '$NEXTCLOUD_DATA_DIR'" >&2
  exit 1
fi

# 5. AdGuard Home writes adguard/conf/AdGuardHome.yaml and everything under
#    adguard/work as the container user. docker-compose.home.yml runs it as uid
#    1000 (user) because AdGuard saves through renameio — temp file in the same
#    directory, chmod 0600, rename — so as root every save produced a brand-new
#    root:root 0600 config that git, running as user, could not even open;
#    chowning it by hand was undone by the next save. A root-owned file left over
#    from an earlier root run is now unreadable for uid 1000 instead, which makes
#    AdGuard abort while parsing its config — and with :53 published that means
#    no DNS for the whole LAN. Refuse to start instead of looping on a resolver
#    that cannot read its own config.
ADGUARD_CONF_DIR="$REPO_ROOT/adguard/conf"
ADGUARD_WORK_DIR="$REPO_ROOT/adguard/work"
for adguard_dir in "$ADGUARD_CONF_DIR" "$ADGUARD_WORK_DIR"; do
  if [ ! -d "$adguard_dir" ]; then
    echo "ERROR: required AdGuard directory '$adguard_dir' is missing." >&2
    echo "       Create it for the container's user (uid 1000) with:" >&2
    echo "         sudo install -d -o 1000 -g 1000 -m 700 '$adguard_dir'" >&2
    exit 1
  fi
done
# Recursive, not just the two top-level directories: the downloaded blocklist
# copies and the query log (work/data/filters/1.txt, work/data/querylog.json*)
# were root-owned too, and uid 1000 cannot read or rewrite those either.
if ! adguard_stale="$(find "$ADGUARD_CONF_DIR" "$ADGUARD_WORK_DIR" ! -uid 1000 -print -quit 2>/dev/null)"; then
  echo "ERROR: cannot inspect '$ADGUARD_CONF_DIR' and '$ADGUARD_WORK_DIR' for their owner." >&2
  exit 1
fi
if [ -n "$adguard_stale" ]; then
  echo "ERROR: '$adguard_stale' is not owned by uid 1000." >&2
  echo "       The adguardhome container runs as uid 1000 and rewrites its config" >&2
  echo "       and data there; as root those writes produced root:root 0600 files" >&2
  echo "       that git cannot read, and a root-owned config makes AdGuard abort." >&2
  echo "       Try: sudo chown -R 1000:1000 '$ADGUARD_CONF_DIR' '$ADGUARD_WORK_DIR'" >&2
  exit 1
fi
for adguard_dir in "$ADGUARD_CONF_DIR" "$ADGUARD_WORK_DIR"; do
  adguard_mode="$(stat -c %a -- "$adguard_dir")"
  if ! (( (8#$adguard_mode & 0700) == 0700 )); then
    echo "ERROR: '$adguard_dir' (mode $adguard_mode) must grant its owner read, write, and search access." >&2
    echo "       Try: sudo chmod -R u+rwX '$adguard_dir'" >&2
    exit 1
  fi
done
ADGUARD_CONF_FILE="$ADGUARD_CONF_DIR/AdGuardHome.yaml"
if [ -e "$ADGUARD_CONF_FILE" ]; then
  adguard_mode="$(stat -c %a -- "$ADGUARD_CONF_FILE")"
  if ! (( (8#$adguard_mode & 0600) == 0600 )); then
    echo "ERROR: '$ADGUARD_CONF_FILE' (mode $adguard_mode) must be readable and writable by its owner (uid 1000)." >&2
    echo "       Try: sudo chmod u+rw '$ADGUARD_CONF_FILE'" >&2
    exit 1
  fi
fi

# 6. baobab scan anchor. docker-compose.home.yml bind-mounts a host directory
#    at /storage, with the 12 curated home trees and the data/log paths below it.
#    baobab's scanner drops children whose st_dev differs from the *scan root's*
#    device unless the scan was started with --all-file-systems
#    (baobab-scanner.vala, ScanFlags.EXCLUDE_MOUNTS), and only the startup scan
#    gets that flag: every GUI-started scan ("This Device" tiles, Reload,
#    recent locations) stops at a filesystem boundary. With /storage on the
#    container's overlayfs, each of those rescans came back as
#    "home - 4.1 kB - 1 item" although the folders were still mounted. The
#    anchor must therefore be a real directory on the *same* filesystem as the
#    trees it holds; a directory anywhere else starts up fine and then quietly
#    breaks every later rescan. It must stay empty apart from the bind targets
#    Docker creates, or host data becomes visible in the web UI under /storage.
BAOBAB_ANCHOR_DIR="/srv/baobab"
BAOBAB_TREE_DIR="/home/user"
if [ ! -d "$BAOBAB_ANCHOR_DIR" ]; then
  echo "ERROR: baobab scan anchor '$BAOBAB_ANCHOR_DIR' does not exist." >&2
  echo "       docker-compose.home.yml mounts it at /storage, next to the trees" >&2
  echo "       baobab analyses. Create it empty and root-owned with:" >&2
  echo "         sudo mkdir -p $BAOBAB_ANCHOR_DIR" >&2
  exit 1
fi
if [ "$(stat -c %d -- "$BAOBAB_ANCHOR_DIR")" != "$(stat -c %d -- "$BAOBAB_TREE_DIR")" ]; then
  echo "ERROR: $BAOBAB_ANCHOR_DIR is not on the filesystem that holds $BAOBAB_TREE_DIR." >&2
  echo "       baobab skips directories on other devices, so every scan started" >&2
  echo "       from the web UI would report empty folder trees." >&2
  exit 1
fi

# Docker creates every bind target below /storage as an empty directory inside
# the anchor: /storage/home plus the 12 curated trees, and the disk1/disk2/log
# mount points. Those are the only entries allowed; anything else placed in the
# anchor shows up in the web UI under /storage (and, inside home/, is not
# shadowed by a read-only mount).
check_anchor_children() {
  local dir="$1" entry name
  shift
  local allowed=("$@")
  for entry in "$dir"/* "$dir"/.[!.]*; do
    if [ ! -e "$entry" ]; then
      continue
    fi
    name="${entry##*/}"
    if [ ! -d "$entry" ]; then
      echo "ERROR: '$entry' in the baobab scan anchor is not a directory." >&2
      echo "       Only empty bind-mount targets may live there." >&2
      exit 1
    fi
    case " ${allowed[*]} " in
      *" $name "*) ;;
      *)
        echo "ERROR: unexpected entry '$entry' in the baobab scan anchor." >&2
        echo "       Only the bind-mount targets Docker creates may live there" >&2
        echo "       (${allowed[*]}); anything else would be visible in the web UI" >&2
        echo "       under /storage." >&2
        exit 1
        ;;
    esac
  done
}

check_anchor_children "$BAOBAB_ANCHOR_DIR" home disk1 disk2 log
check_anchor_children "$BAOBAB_ANCHOR_DIR/home" \
  Videos Documents Downloads Pictures Music Public Desktop "Calibre Library" \
  snap .cache .vscode .vscode-server

# 7. Merge all files into a single backup file. Write atomically so an
#    interrupted/failed config render cannot truncate the existing generated file.
echo "Merging compose files into docker-compose.full.yml..."
FULL_COMPOSE_TMP="$(mktemp "$REPO_ROOT/docker-compose.full.yml.tmp.XXXXXX")"
cleanup() {
  if [ -n "${FULL_COMPOSE_TMP:-}" ]; then
    rm -f -- "$FULL_COMPOSE_TMP"
  fi
}
trap cleanup EXIT
docker compose "${COMPOSE_FILES[@]}" config --no-interpolate > "$FULL_COMPOSE_TMP"
if [ -e docker-compose.full.yml ]; then
  chmod --reference=docker-compose.full.yml "$FULL_COMPOSE_TMP"
else
  chmod 644 "$FULL_COMPOSE_TMP"
fi
mv -f -- "$FULL_COMPOSE_TMP" docker-compose.full.yml
FULL_COMPOSE_TMP=""

# 8. Pull images for registry-backed services.
#    --ignore-buildable skips `stremio` (image: my-stremio-amd:latest, built
#    locally from ./Dockerfile), so we never try to fetch an image that only
#    exists on this host; `up` below (re)builds it when it is missing.
#    --ignore-pull-failures keeps one unreachable registry from aborting the
#    whole start; the failure is still printed by compose.
if [ "$PULL_IMAGES" -eq 1 ]; then
  echo "Pulling images (skipping locally built ones)..."
  if ! docker compose "${COMPOSE_FILES[@]}" pull --ignore-buildable --ignore-pull-failures; then
    echo "WARNING: image pull failed; continuing with images already on disk." >&2
  fi
else
  echo "Skipping image pull (--no-pull)."
fi

# 9. Start the homelab. Pulling was handled explicitly above; never retry
#    registry requests during `up` (especially after a partial pull failure).
#    --remove-orphans also stops containers whose service was renamed or
#    deleted from the split compose files; without it they keep running
#    (and keep their Traefik labels) until someone prunes them by hand.
echo "Starting homelab..."
docker compose "${COMPOSE_FILES[@]}" up -d --pull never --remove-orphans

# 10. Prune dangling images. Re-pulling a moving tag (e.g. :latest) or rebuilding
#    `stremio` untags the previous image, and those accumulate over time.
#    Only dangling images are removed: images still referenced by a container
#    (including the ones just (re)created) and unused-but-tagged images are
#    left untouched. Runs after `up` so containers already point at the new
#    images and the superseded ones become unreferenced.
if [ "$PRUNE_IMAGES" -eq 1 ]; then
  echo "Pruning dangling images..."
  docker image prune -f || echo "WARNING: image prune failed (ignored)." >&2
else
  echo "Skipping image prune (--no-prune)."
fi

echo "Homelab up and docker-compose.full.yml regenerated successfully!"