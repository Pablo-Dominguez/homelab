#!/bin/bash
# Script to stop the full homelab setup
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# 0. Options. Reject anything else: a mistyped flag must not quietly take the
#    stack down (the arguments used to be ignored, so `--help` ran `down`).
for arg in "$@"; do
  case "$arg" in
    -h|--help)
      cat <<'EOF'
Usage: ./stop-homelab.sh

Takes the whole stack down with `docker compose down --remove-orphans`, using
the same compose files, in the same order, as ./start-homelab.sh. There are no
other options; unknown arguments are rejected.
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
  -f docker-compose.homeassistant.yml
)

# 2. Take the stack down. --remove-orphans also removes containers whose
#    service no longer exists in the split compose files, which `down` alone
#    leaves running.
echo "Stopping homelab..."
docker compose "${COMPOSE_FILES[@]}" down --remove-orphans