#!/bin/bash
# Script to start the full homelab setup
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# 1. Define the list of compose files in order
COMPOSE_FILES=(
  -f docker-compose.base.yml
  -f docker-compose.proxy.yml
  -f docker-compose.vpn.yml
  -f docker-compose.media.yml
  -f docker-compose.home.yml
  -f docker-compose.services.yml
  -f docker-compose.immich.yml
  # -f docker-compose.nextcloud.yml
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

# 3. Merge all files into a single backup file
echo "Merging compose files into docker-compose.full.yml..."
docker compose "${COMPOSE_FILES[@]}" config --no-interpolate > docker-compose.full.yml

# 4. Start the homelab
echo "Starting homelab..."
docker compose "${COMPOSE_FILES[@]}" up -d

echo "Homelab started and docker-compose.full.yml created successfully!"