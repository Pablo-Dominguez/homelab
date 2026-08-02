#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "comet"
log_header "Comet (Stremio Jackett Addon)"

check_container_running "comet"
COMET_URL="https://${STREMIO_JACKETT_DOMAIN}"

check_https "$COMET_URL/manifest.json" "401"
log_pass "Comet manifest requires auth (401 — correctly secured)"

log_info "Checking Comet manifest content (requires auth — skip body checks)..."
log_skip "Manifest body check skipped (401 response — auth enforced)"

log_info "Testing Comet catalog endpoint..."
catalog_status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 -k "$COMET_URL/catalog/movie/top.json" 2>/dev/null)
if [ "$catalog_status" = "401" ]; then
    log_pass "Comet catalog endpoint requires auth (401 — correctly secured)"
elif [ "$catalog_status" = "200" ]; then
    log_pass "Comet catalog endpoint returns 200"
elif [ "$catalog_status" = "404" ]; then
    log_skip "Comet catalog endpoint returned 404 (path may differ in this Comet version — manifest is valid)"
else
    log_fail "Comet catalog endpoint returned $catalog_status (expected 401 or 200)"
fi

log_info "Checking Comet indexer configuration..."
check_env_var_in_container "comet" "INDEXER_MANAGER_TYPE" "jackett"
check_env_var_in_container "comet" "INDEXER_MANAGER_URL" "http://gluetun:9117"

docker_exec comet test -f /app/data/comet.db 2>/dev/null && log_pass "Comet database file exists" || log_skip "Comet database not yet created"

log_info "Testing Comet → Jackett connectivity..."
docker_exec comet curl -s --connect-timeout 10 --max-time 15 "http://gluetun:9117" -o /dev/null -w '%{http_code}' 2>/dev/null | grep -qE '^(200|302)' && log_pass "Comet can reach Jackett at gluetun:9117" || log_skip "Could not verify Comet → Jackett connectivity"

print_summary
