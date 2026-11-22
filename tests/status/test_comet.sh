#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "comet"
log_header "Comet (Stremio Jackett Addon)"

check_container_running "comet"
COMET_URL="https://${STREMIO_JACKETT_DOMAIN}"

# Comet is protected by its own PUBLIC_API_TOKEN (/s/<token>/…) instead of
# Traefik basic auth, because Stremio addon fetches cannot send HTTP basic auth.
if [ -z "${PUBLIC_API_TOKEN:-}" ]; then
    log_fail "PUBLIC_API_TOKEN is not set in .env — the Stremio addon API would be unprotected"
else
    log_info "Checking the addon API is token-gated..."
    check_https "$COMET_URL/manifest.json" "404"

    log_info "Checking the tokenized manifest..."
    check_https "$COMET_URL/s/${PUBLIC_API_TOKEN}/manifest.json" "200"
    check_http_body_contains "$COMET_URL/s/${PUBLIC_API_TOKEN}/manifest.json" "stremio.comet.fast"
fi

log_info "Checking /configure is password-gated..."
check_https "$COMET_URL/configure" "200"
check_http_body_contains "$COMET_URL/configure" "Configure Password"

log_info "Checking Comet indexer configuration..."
check_env_var_in_container "comet" "INDEXER_MANAGER_TYPE" "jackett"
check_env_var_in_container "comet" "INDEXER_MANAGER_URL" "http://gluetun:9117"

docker_exec comet test -f /app/data/comet.db 2>/dev/null && log_pass "Comet database file exists" || log_skip "Comet database not yet created"

log_info "Testing Comet → Jackett connectivity..."
docker_exec comet curl -s --connect-timeout 10 --max-time 15 "http://gluetun:9117" -o /dev/null -w '%{http_code}' 2>/dev/null | grep -qE '^(200|302)' && log_pass "Comet can reach Jackett at gluetun:9117" || log_skip "Could not verify Comet → Jackett connectivity"

# Regression guard: Comet queries Jackett once at startup. If it loses the race
# with Jackett's :9117 bind it caches an empty indexer list and every scrape
# returns zero torrents until the next refresh (INDEXER_MANAGER_UPDATE_INTERVAL).
log_info "Checking Comet indexer discovery (startup-race regression)..."
indexer_log=$(docker_cmd logs comet 2>&1 | grep -E 'Updated Jackett indexers|No Jackett indexers available|Error updating Jackett' | tail -1)
if echo "$indexer_log" | grep -q 'Updated Jackett indexers'; then
    log_pass "Comet loaded Jackett indexers:${indexer_log#*Updated Jackett indexers}"
elif [ -z "$indexer_log" ]; then
    log_skip "Comet has not logged an indexer refresh yet"
else
    log_fail "Comet has no usable Jackett indexers (${indexer_log#* - })"
fi

print_summary
