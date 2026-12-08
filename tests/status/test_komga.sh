#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "komga"
log_header "Komga (Comic/Manga Server)"

check_container_running "komga"

# SECURITY.md N6: Komga used to publish 8081:25600. It is a Traefik router now
# (no `auth` middleware on purpose — OPDS/mobile readers cannot send basic auth).
log_info "Verifying Komga is no longer host-published..."
check_port_closed "$HOST_IP" "8081"
check_no_published_ports "komga"

log_info "Verifying Komga is routed through Traefik..."
check_routed_through_traefik "komga"
# The Komga UI answers 200 on the login page. check_router pins the name to
# $HOST_IP so the request is LAN-sourced — through public DNS a hairpinned
# request would be 403 by the allowlist and look like a failure.
check_router "komga.${ADMIN_DOMAIN}" 200

log_info "Checking Komga health..."
# Probe the actuator from inside the container: it needs no credentials, while
# /api/v1/libraries now sits behind Komga's own login (no basic auth any more).
health_body=$(docker_http_get komga "http://127.0.0.1:25600/actuator/health")
if [ -z "$health_body" ]; then
    log_skip "Komga actuator health — not readable inside the container"
elif echo "$health_body" | grep -q '"UP"'; then
    log_pass "Komga actuator health endpoint reports UP"
else
    log_fail "Komga actuator health reports: $health_body"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Books directory check — container checks disabled (remote mode)"
elif docker_exec komga test -d /books 2>/dev/null; then
    log_pass "Books directory /books exists"
else
    log_fail "Books directory /books missing"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Books count check — container checks disabled (remote mode)"
else
    book_count=$(docker_exec komga find /books -type f 2>/dev/null | wc -l)
    [ "$book_count" -gt 0 ] && log_pass "Books directory contains $book_count files" || log_skip "Books directory is empty"
fi

log_info "Checking Komga config and books layout..."
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Config writability check — container checks disabled (remote mode)"
elif docker_exec komga test -w /config 2>/dev/null; then
    log_pass "Config directory /config is writable"
else
    log_fail "Config directory /config is NOT writable"
fi

print_summary
