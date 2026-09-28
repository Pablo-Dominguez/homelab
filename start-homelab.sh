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

# 2. Preflight: the data drive must be a real mount before anything starts.
#    findmnt is used instead of `test -d` because an unmounted drive leaves an
#    empty directory on the root filesystem that `test -d` accepts happily —
#    containers would then write into the 122G root partition.
#    Writability is deliberately not asserted: the Immich container runs as
#    root (uid=0), and Immich's own System Integrity check reports folder
#    status at runtime.
DATA_MOUNT="/mnt/disk1"
# Must match the host paths bind-mounted in the compose files
DATA_PATHS=(
  "/mnt/disk1/immich"              # Immich upload root
  "/mnt/disk1/external_libraries"  # Immich external libraries (read-only)
)

if ! findmnt --mountpoint "$DATA_MOUNT" >/dev/null 2>&1; then
  echo "ERROR: $DATA_MOUNT is not a mounted filesystem." >&2
  echo "       Refusing to start - containers would write to the root filesystem." >&2
  echo "       Try: sudo mount $DATA_MOUNT" >&2
  exit 1
fi

DATA_SOURCE="$(findmnt -n -o SOURCE --mountpoint "$DATA_MOUNT")"
for path in "${DATA_PATHS[@]}"; do
  if [ ! -d "$path" ]; then
    echo "ERROR: $path does not exist. Create it after mounting $DATA_MOUNT." >&2
    exit 1
  fi
  if [ "$(findmnt -n -o SOURCE --target "$path")" != "$DATA_SOURCE" ]; then
    echo "ERROR: $path is not on $DATA_MOUNT ($DATA_SOURCE)." >&2
    exit 1
  fi
done

# 2b. Nextcloud data directory. docker-compose.nextcloud.yml bind-mounts it at
#     /var/www/html/data and Apache runs there as www-data (uid 33). Nextcloud
#     cannot create its own data directory, and when it is missing/root-owned
#     the failure only shows up in the browser during the install wizard as
#     "Cannot create or write into the data directory /var/www/html/data".
#     Refuse to start instead, and never write into the root filesystem.
ROOT_SOURCE="$(findmnt -n -o SOURCE --target /)"
# Value must match .env, falling back to the default in the compose file.
NEXTCLOUD_DATA_DIR="$(sed -n 's/^NEXTCLOUD_DATA_DIR=//p' "$REPO_ROOT/.env" 2>/dev/null | tail -n 1 | tr -d '"\r')"
case "$NEXTCLOUD_DATA_DIR" in
  /*) ;;                                           # absolute path set in .env
  *)  NEXTCLOUD_DATA_DIR="/mnt/disk2/nextcloud" ;; # compose default
esac

if [ ! -d "$NEXTCLOUD_DATA_DIR" ]; then
  echo "ERROR: Nextcloud data dir '$NEXTCLOUD_DATA_DIR' does not exist." >&2
  echo "       It comes from NEXTCLOUD_DATA_DIR in .env (compose default: /mnt/disk2/nextcloud)." >&2
  echo "       Nextcloud runs as www-data (uid 33) and cannot create it itself." >&2
  echo "       Either point NEXTCLOUD_DATA_DIR at the drive you actually use, or create it:" >&2
  echo "         sudo mkdir -p $NEXTCLOUD_DATA_DIR && sudo chown -R 33:33 $NEXTCLOUD_DATA_DIR" >&2
  exit 1
fi
if [ "$(findmnt -n -o SOURCE --target "$NEXTCLOUD_DATA_DIR")" = "$ROOT_SOURCE" ]; then
  echo "ERROR: $NEXTCLOUD_DATA_DIR is on the root filesystem, not on a mounted data drive." >&2
  echo "       Mount the data drive, or point NEXTCLOUD_DATA_DIR in .env at a mounted drive." >&2
  exit 1
fi
if [ "$(stat -c %u "$NEXTCLOUD_DATA_DIR")" != "33" ]; then
  echo "ERROR: $NEXTCLOUD_DATA_DIR is owned by uid $(stat -c %u "$NEXTCLOUD_DATA_DIR"), not www-data (33)." >&2
  echo "       Nextcloud would be unable to write there." >&2
  echo "       Try: sudo chown -R 33:33 $NEXTCLOUD_DATA_DIR" >&2
  exit 1
fi

# 3. Merge all files into a single backup file
echo "Merging compose files into docker-compose.full.yml..."
docker compose "${COMPOSE_FILES[@]}" config --no-interpolate > docker-compose.full.yml

# 4. Pull images for registry-backed services.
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

# 5. Start the homelab
echo "Starting homelab..."
docker compose "${COMPOSE_FILES[@]}" up -d

# 6. Prune dangling images. Re-pulling a moving tag (e.g. :latest) or rebuilding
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