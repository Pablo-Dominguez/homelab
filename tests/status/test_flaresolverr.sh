#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "flaresolverr"
log_header "FlareSolverr (Cloudflare Bypass)"

check_container_running "flaresolverr"
check_network_mode "flaresolverr" "gluetun"

log_info "Checking FlareSolverr health (via gluetun)..."
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "FlareSolverr health check — container checks disabled (remote mode)"
    log_skip "FlareSolverr has no published port — only checkable from host"
else
    # Try from gluetun container (Alpine: wget available)
    health_resp=$(docker_cmd exec gluetun sh -c "wget -qO- --timeout=10 http://localhost:8191 2>/dev/null || curl -s --connect-timeout 10 http://localhost:8191 2>/dev/null" 2>/dev/null)
    if [ -z "$health_resp" ]; then
        # Try from flaresolverr itself
        health_resp=$(docker_cmd exec flaresolverr sh -c "wget -qO- --timeout=10 http://localhost:8191 2>/dev/null || curl -s --connect-timeout 10 http://localhost:8191 2>/dev/null" 2>/dev/null)
    fi

    if echo "$health_resp" | grep -q 'FlareSolverr\|OK\|healthy\|version'; then
        log_pass "FlareSolverr health endpoint responds correctly"
        $VERBOSE && echo "    Response: $health_resp"
    else
        log_fail "FlareSolverr health endpoint not responding — response: ${health_resp:0:200}"
    fi
fi

check_process_in_container "flaresolverr" "flaresolverr\|python\|node"

log_info "Testing internet connectivity through flaresolverr (via VPN)..."
docker_exec flaresolverr curl -s --connect-timeout 10 --max-time 15 "https://www.google.com" -o /dev/null -w '%{http_code}' 2>/dev/null | grep -qE '^(200|301|302)' && log_pass "FlareSolverr can reach internet through VPN" || log_skip "Could not verify FlareSolverr internet access"

print_summary
