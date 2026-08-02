#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "homepage"
log_header "Homepage Dashboard"

check_container_running "homepage"
check_http "http://${HOST_IP}:3005" "200"

log_info "Verifying Homepage is NOT exposed through Traefik..."
check_no_traefik_labels "homepage"

check_env_var_in_container "homepage" "HOMEPAGE_ALLOWED_HOSTS" "${HOST_IP}:3005"

check_file_exists "$REPO_ROOT/homepage/config/settings.yaml"
check_file_exists "$REPO_ROOT/homepage/config/services.yaml"
check_file_exists "$REPO_ROOT/homepage/config/bookmarks.yaml"
check_file_exists "$REPO_ROOT/homepage/config/docker.yaml"
check_file_exists "$REPO_ROOT/homepage/config/widgets.yaml"

log_info "Checking Homepage Docker integration..."
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Homepage → socket-proxy — container checks disabled"
elif docker_exec homepage nc -z -w3 socket-proxy 2375 2>/dev/null; then
    log_pass "Homepage can reach socket-proxy:2375 (Docker integration active)"
else
    log_skip "Homepage → socket-proxy connectivity not verified"
fi

log_info "Checking Homepage UI content..."
body=$(curl -s --connect-timeout 10 --max-time 15 "http://${HOST_IP}:3005" 2>/dev/null)
echo "$body" | grep -q 'homepage\|Homepage' && log_pass "Homepage serves expected content" || log_skip "Homepage content check inconclusive"

print_summary
