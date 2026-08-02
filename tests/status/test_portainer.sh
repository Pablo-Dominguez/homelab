#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "portainer"
log_header "Portainer (Container Management)"

check_container_running "portainer"
PORTAINER_URL="http://${HOST_IP}:9000"
check_http "$PORTAINER_URL" "200"

log_info "Verifying Portainer is NOT exposed through Traefik..."
check_no_traefik_labels "portainer"

log_info "Checking Docker socket mount..."
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Portainer Docker socket — Docker checks disabled"
elif ! docker_cmd inspect portainer --format '{{.State.Status}}' > /dev/null 2>&1; then
    log_skip "Portainer Docker socket — container not accessible"
else
    mounts=$(docker_cmd inspect portainer --format '{{json .Mounts}}' 2>/dev/null)
    echo "$mounts" | grep -q 'docker.sock' && log_pass "Docker socket mounted in Portainer" || log_fail "Docker socket NOT mounted"
fi

log_info "Checking Portainer API..."
api_status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 "$PORTAINER_URL/api/status" 2>/dev/null)
[ "$api_status" = "200" ] || [ "$api_status" = "401" ] && log_pass "Portainer API responds correctly" || log_fail "Portainer API returned status $api_status"

check_dir_exists "$REPO_ROOT/portainer/data"

log_info "Checking Portainer network isolation..."
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Portainer network isolation — Docker checks disabled"
elif ! docker_cmd inspect portainer --format '{{.State.Status}}' > /dev/null 2>&1; then
    log_skip "Portainer network isolation — container not accessible"
else
    net_list=$(docker_cmd inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' portainer 2>/dev/null)
    echo "$net_list" | grep -q 'proxy' && log_fail "Portainer is on proxy network" || log_pass "Portainer is NOT on proxy network (correctly isolated)"
fi

print_summary
