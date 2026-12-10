#!/bin/bash
# Script to stop the full homelab setup
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib/compose.sh
source "$REPO_ROOT/scripts/lib/compose.sh"

# 0. Options. Reject anything else: a mistyped flag must not quietly take the
#    stack down (the arguments used to be ignored, so `--help` ran `down`).
for arg in "$@"; do
  case "$arg" in
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/stop-homelab.sh

Takes the whole stack down with `docker compose down --remove-orphans`, using
the same compose files, in the same order, as ./scripts/start-homelab.sh. There are no
other options; unknown arguments are rejected.
EOF
      exit 0 ;;
    *)
      echo "ERROR: unknown option: $arg (try --help)" >&2
      exit 2 ;;
  esac
done

# 1. The compose file list lives in scripts/lib/compose.sh (shared with
#    start-homelab.sh, scripts/upgrade-nextcloud.sh and audit/lib-images.sh).
homelab_check_compose_files

# 2. Preflight: `down` needs the Docker daemon just like `up`. Report the fix
#    instead of letting `docker compose` print an opaque socket error.
if ! docker info >/dev/null 2>&1; then
  echo "ERROR: cannot access the Docker daemon." >&2
  echo "       Start Docker and ensure this user can run 'docker'." >&2
  echo "       On hosts where only root can use the socket, run:" >&2
  echo "         sudo ./scripts/stop-homelab.sh" >&2
  exit 1
fi

# 3. Take the stack down. --remove-orphans also removes containers whose
#    service no longer exists in the split compose files, which `down` alone
#    leaves running.
echo "Stopping homelab..."
docker compose "${HOMELAB_COMPOSE_ARGS[@]}" down --remove-orphans
