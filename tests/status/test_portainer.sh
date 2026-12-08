#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "portainer"
log_header "Portainer (Container Management)"

check_container_running "portainer"

# SECURITY.md N6/C1: Portainer used to publish :9000 on the host. It is a
# Traefik router now, behind the LAN/WireGuard allowlist and the shared basic
# auth (the raw docker.sock mount stays — see the socket check below).
log_info "Verifying Portainer is no longer host-published..."
check_port_closed "$HOST_IP" "9000"
check_no_published_ports "portainer"

log_info "Verifying Portainer is routed through Traefik..."
check_routed_through_traefik "portainer"
# 401 is the wanted answer: the `auth` middleware answers before Portainer's
# own login page is served. check_router pins the name to $HOST_IP so the
# request is LAN-sourced (a hairpinned WAN request is 403 by design).
check_router "portainer.${ADMIN_DOMAIN}" 401
# Portainer's API must be behind the same middleware — a 200 here would mean
# the auth chain is missing.
check_router "portainer.${ADMIN_DOMAIN}" 401 /api/status

log_info "Checking Docker socket mount..."
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Portainer Docker socket — Docker checks disabled"
elif ! docker_cmd inspect portainer --format '{{.State.Status}}' > /dev/null 2>&1; then
    log_skip "Portainer Docker socket — container not accessible"
else
    mounts=$(docker_cmd inspect portainer --format '{{json .Mounts}}' 2>/dev/null)
    echo "$mounts" | grep -q 'docker.sock' && log_pass "Docker socket mounted in Portainer" || log_fail "Docker socket NOT mounted"
fi

check_dir_exists "$REPO_ROOT/portainer/data"

log_info "Checking Portainer network isolation..."
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Portainer network isolation — Docker checks disabled"
elif ! docker_cmd inspect portainer --format '{{.State.Status}}' > /dev/null 2>&1; then
    log_skip "Portainer network isolation — container not accessible"
else
    net_list=$(docker_cmd inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' portainer 2>/dev/null)
    echo "$net_list" | grep -q 'proxy' && log_pass "Portainer is on proxy_network (Traefik can reach it)" || log_fail "Portainer is NOT on proxy_network — Traefik cannot route it"
    echo "$net_list" | grep -q 'docker-socket' && log_skip "Portainer also on docker-socket (socket-proxy, harmless)" || true
fi

print_summary
