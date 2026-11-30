#!/bin/bash
# ============================================================
# Homelab Test Configuration
# ============================================================
# Override these in your shell or create a tests/status/.env file.
# ============================================================

# --- Guard: a library, not a program ---------------------------------------
# Executing this file prints the detected mode and exits 0, which reads like a
# passing test run. It is only meaningful when sourced by run_all.sh or a
# test_*.sh.
if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "ERROR: tests/status/_config.sh is a library, not a program — it must be sourced." >&2
  echo "       Run the suite instead: bash tests/status/run_all.sh [--service NAME] [-v]" >&2
  exit 2
fi

# The homelab host IP or hostname (required for remote testing)
# If empty, tests assume they're running ON the homelab host.
HOMELAB_HOST="${HOMELAB_HOST:-}"

# SSH user for remote docker commands (default: current user)
HOMELAB_SSH_USER="${HOMELAB_SSH_USER:-${USER:-$(id -un)}}"

# Docker host override (e.g. ssh://user@192.168.1.100 or tcp://192.168.1.100:2375)
# If set, docker commands use this instead of the local socket.
DOCKER_HOST="${DOCKER_HOST:-}"

# If set to 1, skip all file existence checks (useful when
# running from a laptop on the same network without SSH access).
SKIP_FILE_CHECKS="${SKIP_FILE_CHECKS:-0}"

# If set to 1, skip all docker exec / container introspection checks.
SKIP_CONTAINER_CHECKS="${SKIP_CONTAINER_CHECKS:-0}"

# If set to 1, skip docker container running checks (docker ps).
SKIP_DOCKER_CHECKS="${SKIP_DOCKER_CHECKS:-0}"

# ============================================================
# Auto-detection of run mode
# ============================================================

# Color codes (defined here so _config.sh can use them independently)
_CONFIG_BLUE='\033[0;34m'
_CONFIG_GREEN='\033[0;32m'
_CONFIG_NC='\033[0m'

# Figure out if we're on the homelab host or a remote machine.
detect_run_mode() {
    local -a _detect_cmd
    local _docker_access
    # If any SKIP_* is explicitly set by the user, respect it
    if [ "${SKIP_CONTAINER_CHECKS}" = "1" ] || [ "${SKIP_DOCKER_CHECKS}" = "1" ]; then
        REMOTE_MODE=1
        export REMOTE_MODE NETWORK_ONLY SKIP_DOCKER_CHECKS SKIP_CONTAINER_CHECKS SKIP_FILE_CHECKS
        return
    fi

    # Determine which docker command works *without prompting*. Detection runs
    # for every test invocation (and before any output), so it must never block
    # on a password prompt: only `sudo -n` is attempted here. If that fails,
    # _helpers.sh warns and switches to `sudo docker` for the actual checks.
    _detect_cmd=(docker)
    _docker_access=false
    if docker ps --format '{{.Names}}' > /dev/null 2>&1; then
        _docker_access=true
    elif sudo -n docker ps --format '{{.Names}}' > /dev/null 2>&1; then
        _detect_cmd=(sudo docker)
        _docker_access=true
    fi

    # Try local docker
    if [ "$_docker_access" = "true" ] &&
        "${_detect_cmd[@]}" ps --format '{{.Names}}' 2>/dev/null | grep -qE 'traefik|adguardhome|portainer'; then
        REMOTE_MODE=0
        NETWORK_ONLY=0
        REMOTE_DOCKER=""
        REMOTE_FS=""
        # If we needed sudo for detection, export the flag for docker_cmd
        if [ "${_detect_cmd[0]}" = "sudo" ]; then
            export _USE_SUDO=true
        fi
        export REMOTE_MODE NETWORK_ONLY REMOTE_DOCKER REMOTE_FS _USE_SUDO
        return
    fi

    # If HOMELAB_HOST is set, try SSH docker
    if [ -n "$HOMELAB_HOST" ]; then
        if ssh -o ConnectTimeout=5 -o BatchMode=yes "${HOMELAB_SSH_USER}@${HOMELAB_HOST}" \
            "docker ps --format '{{.Names}}'" 2>/dev/null | grep -qE 'traefik|adguardhome|portainer'; then
            REMOTE_MODE=1
            NETWORK_ONLY=0
            REMOTE_DOCKER="ssh ${HOMELAB_SSH_USER}@${HOMELAB_HOST}"
            REMOTE_FS="${HOMELAB_SSH_USER}@${HOMELAB_HOST}"
            SKIP_DOCKER_CHECKS=0
            SKIP_CONTAINER_CHECKS=0
            SKIP_FILE_CHECKS=0
            export REMOTE_MODE NETWORK_ONLY REMOTE_DOCKER REMOTE_FS SKIP_DOCKER_CHECKS SKIP_CONTAINER_CHECKS SKIP_FILE_CHECKS
            return
        fi
    fi

    # Network-only remote mode (laptop on same LAN, no Docker access)
    if [ -n "$HOMELAB_HOST" ]; then
        if ping -c 1 -W 2 "$HOMELAB_HOST" > /dev/null 2>&1; then
            REMOTE_MODE=1
            NETWORK_ONLY=1
            SKIP_DOCKER_CHECKS=1
            SKIP_CONTAINER_CHECKS=1
            SKIP_FILE_CHECKS=1
            export REMOTE_MODE NETWORK_ONLY SKIP_DOCKER_CHECKS SKIP_CONTAINER_CHECKS SKIP_FILE_CHECKS
            return
        fi
    fi

    # Default: assume local
    REMOTE_MODE=0
    NETWORK_ONLY=0
    # Docker could not be probed as this user (plain and `sudo -n` both failed),
    # so print_run_mode must not claim a local daemon was detected.
    _DOCKER_ASSUMED=1
    export REMOTE_MODE NETWORK_ONLY _DOCKER_ASSUMED
}

# Print a human-readable summary of the detected mode.
# Only prints once per session (guarded by _DETECT_PRINTED).
print_run_mode() {
    if [ "${_DETECT_PRINTED:-}" = "1" ]; then
        return
    fi
    if [ "$REMOTE_MODE" = "1" ]; then
        if [ "$NETWORK_ONLY" = "1" ]; then
            echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}  Network-only remote mode — ${HOMELAB_HOST} is reachable"
            echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}    → Docker checks:  SKIPPED"
            echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}    → Container introspection: SKIPPED"
            echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}    → File system checks: SKIPPED"
        else
            echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}  Remote mode via ${REMOTE_DOCKER:-DOCKER_HOST}"
        fi
    elif [ "${_DOCKER_ASSUMED:-}" = "1" ]; then
        echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}  Assumed local host — Docker not reachable as ${USER:-$(id -un)}"
        echo -e "${_CONFIG_BLUE}[INFO]${_CONFIG_NC}    → docker checks will use 'sudo docker' (may prompt once)"
    else
        echo -e "${_CONFIG_GREEN}[INFO]${_CONFIG_NC}  Running on homelab host (local Docker detected)"
    fi
    export _DETECT_PRINTED=1
}

# docker_cmd: runs docker on the correct host
docker_cmd() {
    if [ "${_USE_SUDO:-false}" = "true" ]; then
        sudo docker "$@"
    elif [ -n "$REMOTE_DOCKER" ]; then
        $REMOTE_DOCKER docker "$@"
    else
        docker "$@"
    fi
}

# remote_file_exists: checks if a file exists, local or remote
remote_file_exists() {
    local path="$1"
    if [ "$SKIP_FILE_CHECKS" = "1" ]; then
        return 2  # special: "skipped"
    fi
    if [ -n "$REMOTE_FS" ]; then
        ssh "$REMOTE_FS" "test -f $path" 2>/dev/null
    else
        test -f "$path" 2>/dev/null
    fi
}

# remote_stat: gets file stat info
remote_stat() {
    local path="$1"
    local format="$2"
    if [ "$SKIP_FILE_CHECKS" = "1" ]; then
        echo ""
        return 1
    fi
    if [ -n "$REMOTE_FS" ]; then
        ssh "$REMOTE_FS" "stat -c '$format' $path" 2>/dev/null
    else
        stat -c "$format" "$path" 2>/dev/null
    fi
}

# ============================================================
# One-time detection wrapper
# ============================================================
# Called once by the orchestrator and again by each test script.
# Uses _DETECT_RUN_MODE_DONE (exported) to skip re-detection while
# still inheriting exported variables from the first run.

detect_run_mode_once() {
    if [ "${_DETECT_RUN_MODE_DONE:-}" = "1" ]; then
        # Re-read from exported environment (set by first detection)
        REMOTE_MODE="${REMOTE_MODE:-0}"
        NETWORK_ONLY="${NETWORK_ONLY:-0}"
        SKIP_DOCKER_CHECKS="${SKIP_DOCKER_CHECKS:-0}"
        SKIP_CONTAINER_CHECKS="${SKIP_CONTAINER_CHECKS:-0}"
        SKIP_FILE_CHECKS="${SKIP_FILE_CHECKS:-0}"
        REMOTE_DOCKER="${REMOTE_DOCKER:-}"
        REMOTE_FS="${REMOTE_FS:-}"
        _USE_SUDO="${_USE_SUDO:-false}"
        return
    fi
    detect_run_mode
    print_run_mode
    export _DETECT_RUN_MODE_DONE=1
}
