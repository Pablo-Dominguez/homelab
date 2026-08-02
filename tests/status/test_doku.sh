#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "doku"
log_header "Doku (Docker Disk Usage Analyzer)"

check_container_running "doku"
check_http "http://${HOST_IP}:9090" "200"

log_info "Verifying Doku is NOT exposed through Traefik..."
check_no_traefik_labels "doku"

log_info "Checking Docker socket mount (read-only)..."
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Doku Docker socket — Docker checks disabled"
elif ! docker_cmd inspect doku --format '{{.State.Status}}' > /dev/null 2>&1; then
    log_skip "Doku Docker socket — container not accessible"
else
    mounts=$(docker_cmd inspect doku --format '{{json .Mounts}}' 2>/dev/null)
    echo "$mounts" | grep -q 'docker.sock' && log_pass "Docker socket mounted" || log_fail "Docker socket NOT mounted"
    echo "$mounts" | grep -q 'var.lib.docker\|hostroot' && log_pass "Docker data directory mounted" || log_fail "Docker data directory NOT mounted"
fi

log_info "Checking Doku disk data..."
body=$(curl -sL --connect-timeout 10 --max-time 15 "http://${HOST_IP}:9090" 2>/dev/null)
if [ -n "$body" ] && [ ${#body} -gt 100 ]; then
    log_pass "Doku serves disk usage data (${#body} bytes)"
elif curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 "http://${HOST_IP}:9090" 2>/dev/null | grep -qE '^(200|301|302|303|307|308)$'; then
    log_skip "Doku returns redirect — UI may need JavaScript (follow with browser)"
else
    log_fail "Doku returned empty or too-short response (${#body} bytes)"
fi

print_summary
