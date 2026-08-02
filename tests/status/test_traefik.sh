#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "traefik"
log_header "Traefik Reverse Proxy"

TRAEFIK_URL="https://${DOMAIN}"
DASHBOARD_URL="${TRAEFIK_URL}/dashboard/"

check_container_running "traefik"
check_container_healthy "traefik"
check_http_unauthorized "$DASHBOARD_URL" "401"
check_http_redirect_to_https "http://${DOMAIN}/dashboard/"
check_tls_cert "$DOMAIN" 443
check_header "$DASHBOARD_URL" "x-content-type-options" "nosniff"
check_header "$DASHBOARD_URL" "x-frame-options" "DENY"
check_header "$DASHBOARD_URL" "strict-transport-security" "max-age=31536000"

# Access log
log_checked=false
if [ -f "$REPO_ROOT/traefik/logs/access.log" ]; then
    log_pass "File exists: $REPO_ROOT/traefik/logs/access.log"
    log_age=$(stat -c %Y "$REPO_ROOT/traefik/logs/access.log" 2>/dev/null)
    now=$(date +%s)
    if [ -n "$log_age" ] && [ "$log_age" -gt 0 ]; then
        age_sec=$((now - log_age))
        if [ "$age_sec" -lt 300 ]; then
            log_pass "Traefik access log is actively written (${age_sec}s ago)"
        elif [ "$age_sec" -lt 3600 ]; then
            log_skip "Traefik access log last written ${age_sec}s ago"
        else
            log_fail "Traefik access log last written ${age_sec}s ago — may not be active"
        fi
        log_checked=true
    fi
fi
if ! $log_checked; then
    log_skip "Traefik access log not on local disk (remote mode)"
fi

check_https "https://${DOMAIN}/whoami" "401"

log_info "Testing rate limiting (60 rapid requests)..."
rate_limited=false
for i in $(seq 1 60); do
    status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 -k "${TRAEFIK_URL}/dashboard/" 2>/dev/null)
    if [ "$status" = "429" ]; then rate_limited=true; break; fi
done
if $rate_limited; then
    log_pass "Rate limiting active — got 429 Too Many Requests"
else
    log_skip "Rate limiting not triggered with 60 requests"
fi

check_file_exists "$REPO_ROOT/traefik/acme.json"

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Traefik internal API — container checks disabled (remote mode)"
elif docker_exec traefik wget -qO- --timeout=5 http://localhost:8080/api/rawdata 2>/dev/null | jq -e '.routers' > /dev/null 2>&1; then
    log_pass "Traefik internal API returns valid data"
else
    log_fail "Traefik internal API not reachable"
fi

log_info "Checking dashboard router middleware chain..."
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Dashboard middleware chain — container checks disabled (remote mode)"
else
    middlewares=$(docker_exec traefik wget -qO- --timeout=5 http://localhost:8080/api/http/routers/api@docker 2>/dev/null | jq -r '.middlewares[]?' 2>/dev/null)
    for mw in crowdsec ratelimit sec-headers auth; do
        if echo "$middlewares" | grep -q "$mw"; then
            log_pass "Dashboard router has '$mw' middleware"
        else
            log_fail "Dashboard router missing '$mw' middleware"
        fi
    done
fi

print_summary
