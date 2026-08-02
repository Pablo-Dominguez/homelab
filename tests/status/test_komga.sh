#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "komga"
log_header "Komga (Comic/Manga Server)"

check_container_running "komga"
KOMGA_URL="http://${HOST_IP}:8081"

check_http "$KOMGA_URL" "200"
check_http_json "$KOMGA_URL/api/v1/libraries" "."

log_info "Checking Komga libraries..."
libs_resp=$(curl -s --connect-timeout 10 --max-time 15 "$KOMGA_URL/api/v1/libraries" 2>/dev/null)
lib_count=$(echo "$libs_resp" | jq '. | length' 2>/dev/null)
[ -n "$lib_count" ] && [ "$lib_count" -gt 0 ] && log_pass "Komga has $lib_count library/libraries" || log_skip "Komga has no libraries yet"
$VERBOSE && echo "$libs_resp" | jq -r '.[].name' 2>/dev/null

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Books directory check — container checks disabled (remote mode)"
elif docker_exec komga test -d /books 2>/dev/null; then
    log_pass "Books directory /books exists"
else
    log_fail "Books directory /books missing"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Config writability check — container checks disabled (remote mode)"
else
    book_count=$(docker_exec komga find /books -type f 2>/dev/null | wc -l)
    [ "$book_count" -gt 0 ] && log_pass "Books directory contains $book_count files" || log_skip "Books directory is empty"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Config writability check — container checks disabled (remote mode)"
elif docker_exec komga test -w /config 2>/dev/null; then
    log_pass "Config directory /config is writable"
else
    log_fail "Config directory /config is NOT writable"
fi

log_info "Checking Komga health..."
health_status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 "$KOMGA_URL/actuator/health" 2>/dev/null)
[ "$health_status" = "200" ] && log_pass "Komga actuator health endpoint OK" || log_skip "Komga actuator returned $health_status"

print_summary
