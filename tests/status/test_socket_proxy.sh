#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "socket-proxy"
log_header "Socket Proxy (docker-socket-proxy)"

check_container_running "docker-socket-proxy"

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Socket proxy reachability — container checks disabled (remote mode)"
elif docker_exec traefik nc -z -w3 socket-proxy 2375 2>/dev/null; then
    log_pass "Socket proxy reachable at socket-proxy:2375 from traefik container"
else
    log_fail "Socket proxy NOT reachable at socket-proxy:2375 from traefik container"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Socket proxy permission check — container checks disabled (remote mode)"
else
    if docker_exec traefik curl -s --connect-timeout 5 --max-time 10 \
        'http://socket-proxy:2375/v1.50/images/json' 2>/dev/null | grep -q '403\|permission\|denied\|forbidden'; then
        log_pass "Socket proxy correctly denies IMAGES endpoint"
    else
        img_resp=$(docker_exec traefik curl -s --connect-timeout 5 --max-time 10 \
            'http://socket-proxy:2375/v1.50/images/json' 2>/dev/null | head -c 200)
        if [ -z "$img_resp" ]; then
            log_pass "Socket proxy IMAGES endpoint returned empty (likely blocked)"
        else
            log_fail "Socket proxy may NOT be restricting permissions — got: ${img_resp:0:100}"
        fi
    fi
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Socket proxy CONTAINERS endpoint — container checks disabled (remote mode)"
else
    containers_resp=$(docker_exec traefik curl -s --connect-timeout 5 --max-time 10 \
        'http://socket-proxy:2375/v1.50/containers/json' 2>/dev/null | head -c 100)
    if echo "$containers_resp" | grep -q '\[{'; then
        log_pass "Socket proxy correctly allows CONTAINERS endpoint"
    else
        log_fail "Socket proxy CONTAINERS endpoint not working — got: ${containers_resp:0:100}"
    fi
fi

if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Socket proxy network check — Docker checks disabled (remote mode)"
else
    net_check=$(docker_cmd inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' docker-socket-proxy 2>/dev/null)
    if echo "$net_check" | grep -q 'docker-socket'; then
        log_pass "Socket proxy is on docker-socket network"
    else
        log_fail "Socket proxy NOT on docker-socket network (got: $net_check)"
    fi
fi

print_summary
