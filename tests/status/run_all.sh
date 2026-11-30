#!/bin/bash
# ============================================================
# Homelab Test Orchestrator — Runs all service tests
# ============================================================
# Usage:
#   bash run_all.sh                         # Run all tests
#   HOMELAB_HOST=192.168.1.100 bash run_all.sh  # Remote mode
#   bash run_all.sh --service traefik       # Run only Traefik tests
#   bash run_all.sh --verbose               # Verbose output
#   bash run_all.sh -v                      # Same
#   bash run_all.sh --service fava -v       # Verbose, single service
#
# Remote mode (laptop on same LAN):
#   HOMELAB_HOST=192.168.1.100 bash run_all.sh
#   → Docker checks are skipped, file checks are skipped,
#     but network-based checks (HTTP, DNS, ports) still work.
# ============================================================
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source config and run detection
if [ -f "$SCRIPT_DIR/_config.sh" ]; then
    source "$SCRIPT_DIR/_config.sh"
    detect_run_mode_once
fi

# Quick check if .env is loaded (without sourcing all of _helpers.sh)
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="$REPO_ROOT/.env"
ENV_LOADED=false
if [ -f "$ENV_FILE" ]; then
    _env_head=$(head -c 500 "$ENV_FILE" 2>/dev/null)
    if echo "$_env_head" | grep -vE '^\s*(#|$)' | grep -qE '^[A-Za-z_][A-Za-z0-9_]*='; then
        ENV_LOADED=true
    fi
fi

# Export key variables so test subprocesses inherit them
export REMOTE_MODE NETWORK_ONLY SKIP_DOCKER_CHECKS SKIP_CONTAINER_CHECKS SKIP_FILE_CHECKS HOMELAB_HOST _USE_SUDO

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# --- Parse arguments ---
VERBOSE_FLAG=""
SINGLE_SERVICE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -v|--verbose) VERBOSE_FLAG="--verbose" ;;
        --service) SINGLE_SERVICE="$2"; shift ;;
        *) echo "Unknown argument: $1"; exit 1 ;;
    esac
    shift
done

# --- Define all tests in order ---
# Order: infrastructure first, then VPN, then media, then home/services
ALL_TESTS=(
    "socket_proxy:Socket Proxy"
    "traefik:Traefik Reverse Proxy"
    "crowdsec:CrowdSec IDS"
    "duckdns:DuckDNS"
    "wireguard:WireGuard VPN"
    "gluetun:Gluetun VPN Gateway"
    "stremio:Stremio Server"
    "flaresolverr:FlareSolverr"
    "jackett:Jackett"
    "comet:Comet Addon"
    "komga:Komga"
    "adguard:AdGuard Home"
    "homepage:Homepage Dashboard"
    "portainer:Portainer"
    "doku:Doku"
    "homeassistant:Home Assistant"
    "fava:Fava Ledger"
    "markets:Markets Dashboard"
    "price_fetcher:Price Fetcher"
)

# --- Run tests ---
declare -A RESULTS
declare -A DURATIONS
TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0
OVERALL_START=$(date +%s)

echo ""
echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}${CYAN}║        HOMELAB SERVICE TEST SUITE                   ║${NC}"
echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "Started at: $(date '+%Y-%m-%d %H:%M:%S')"
if [ "$REMOTE_MODE" = "1" ]; then
    echo -e "Run mode:  ${YELLOW}REMOTE${NC} (${HOMELAB_HOST:-${HOST_IP:-unknown}})"
    if [ "$NETWORK_ONLY" = "1" ]; then
        echo -e "           ${YELLOW}Network-only — Docker + file checks skipped${NC}"
    fi
else
    _sudo_note=""
    [ "${_USE_SUDO:-false}" = "true" ] && _sudo_note=" (using sudo)"
    echo -e "Run mode:  ${GREEN}LOCAL${NC}${_sudo_note}"
fi
echo -e "Verbose:   ${VERBOSE_FLAG:+${GREEN}ON${NC}}${VERBOSE_FLAG:-${YELLOW}OFF${NC}}"
if ! $ENV_LOADED; then
    echo -e "           ${YELLOW}⚠ .env not loaded — TLS/domain checks will use fallback values${NC}"
    echo -e "           ${YELLOW}  → Run 'git-crypt unlock' or set DOMAIN in environment${NC}"
fi
echo ""

for entry in "${ALL_TESTS[@]}"; do
    TEST_NAME="${entry%%:*}"
    TEST_LABEL="${entry##*:}"

    # Skip if --service is set and doesn't match
    if [ -n "$SINGLE_SERVICE" ] && [ "$TEST_NAME" != "$SINGLE_SERVICE" ]; then
        continue
    fi

    TEST_FILE="$SCRIPT_DIR/test_${TEST_NAME}.sh"

    if [ ! -f "$TEST_FILE" ]; then
        echo -e "${RED}[MISSING]${NC} Test file not found: test_${TEST_NAME}.sh"
        continue
    fi

    echo -e "${BOLD}${BLUE}┌─ ${TEST_LABEL} ──────────────────────────────────────────┐${NC}"

    TEST_START=$(date +%s)
    bash "$TEST_FILE" $VERBOSE_FLAG
    EXIT_CODE=$?
    TEST_END=$(date +%s)
    DURATION=$((TEST_END - TEST_START))

    if [ $EXIT_CODE -eq 0 ]; then
        RESULTS[$TEST_NAME]="${GREEN}PASS${NC}"
        TOTAL_PASS=$((TOTAL_PASS + 1))
        echo -e "${BOLD}${BLUE}└─ ${GREEN}✓ PASS${NC} ${BLUE}(took ${DURATION}s)${NC}"
    else
        RESULTS[$TEST_NAME]="${RED}FAIL${NC}"
        TOTAL_FAIL=$((TOTAL_FAIL + 1))
        echo -e "${BOLD}${BLUE}└─ ${RED}✗ FAIL${NC} ${BLUE}(took ${DURATION}s)${NC}"
    fi

    echo ""
done

# --- Summary ---
OVERALL_END=$(date +%s)
OVERALL_DURATION=$((OVERALL_END - OVERALL_START))
TOTAL_TESTS=$((TOTAL_PASS + TOTAL_FAIL))

echo ""
echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}${CYAN}║              TEST SUITE SUMMARY                     ║${NC}"
echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
echo ""

# Print table
printf "  %-22s %s\n" "SERVICE" "RESULT"
printf "  %-22s %s\n" "──────────────────────" "──────"
for entry in "${ALL_TESTS[@]}"; do
    TEST_NAME="${entry%%:*}"
    TEST_LABEL="${entry##*:}"

    if [ -n "$SINGLE_SERVICE" ] && [ "$TEST_NAME" != "$SINGLE_SERVICE" ]; then
        continue
    fi

    printf "  %-22s %b\n" "$TEST_LABEL" "${RESULTS[$TEST_NAME]:-${YELLOW}SKIP${NC}}"
done

echo ""
printf "  %-22s %s\n" "──────────────────────" "──────"
printf "  %-22s ${GREEN}%d passed${NC}\n" "TOTAL" "$TOTAL_PASS"
if [ "$TOTAL_FAIL" -gt 0 ]; then
    printf "  %-22s ${RED}%d failed${NC}\n" "" "$TOTAL_FAIL"
fi
echo ""
echo -e "  Duration: ${OVERALL_DURATION}s"
echo -e "  Finished: $(date '+%Y-%m-%d %H:%M:%S')"
echo ""

if [ "$TOTAL_FAIL" -eq 0 ]; then
    echo -e "${GREEN}${BOLD}  ✓ ALL TESTS PASSED${NC}"
    echo ""
    exit 0
else
    echo -e "${RED}${BOLD}  ✗ ${TOTAL_FAIL} TEST(S) FAILED${NC}"
    echo ""
    exit 1
fi
