#!/usr/bin/env bash
# lib-images.sh — Single source of truth for the registry images used by the
# homelab stack.
#
# Sourced (not executed). Requires: cwd == REPO_ROOT (the compose file paths
# below are relative to the repo root).
#
# Exposes:
#   COMPOSE_FILES[] — the split compose files, from scripts/lib/compose.sh (the merge
#                     order lives there; docker-compose.full.yml is generated
#                     by start-homelab.sh and deliberately excluded).
#   LOCAL_BUILDS[]  — locally built images (they have a `build:` stanza) and
#                     therefore exist in no registry.
#   derive_images    — prints active registry `image:` refs, one per line,
#                      deduped and with local builds removed.

# --- Guard: a library, not a program ---------------------------------------
# Executing this file just defines helpers and exits 0, which reads like a
# passing scan. Source it from the scripts that need it.
if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "ERROR: audit/lib-images.sh is a library, not a program — it must be sourced." >&2
  echo "       ./audit/scan-vulnerabilities.sh and ./audit/check-image-tags.sh source it:" >&2
  echo "         source audit/lib-images.sh && derive_images" >&2
  exit 2
fi

# The list itself lives in scripts/lib/compose.sh so `up`, `down`, the Nextcloud
# upgrade and this scan can never disagree about which files make up the stack.
# shellcheck source=../scripts/lib/compose.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/lib/compose.sh"
COMPOSE_FILES=( "${HOMELAB_COMPOSE_FILES[@]}" )

# Locally built images. `markets` deliberately needs no entry here: its compose
# service has only `build:` and no `image:`, so derive_images never emits it. If
# an `image:` is ever added there, add that ref here too, otherwise the CVE scan
# tries to pull a registry image that does not exist.
LOCAL_BUILDS=( "my-stremio-amd:latest" )

is_local_build() {
  local img="$1" ref
  for ref in "${LOCAL_BUILDS[@]}"; do
    [[ "$img" == "$ref" ]] && return 0
  done
  return 1
}

derive_images() {
  local img
  while IFS= read -r img; do
    is_local_build "$img" || printf '%s\n' "$img"
  done < <(
    grep -hE '^[[:space:]]*image:[[:space:]]*[^[:space:]]+' "${COMPOSE_FILES[@]}" \
      | sed -E 's/^[[:space:]]*image:[[:space:]]*//; s/[[:space:]]*$//; s/"//g' \
      | sort -u
  )
}
