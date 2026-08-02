#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "jackett"
log_header "Jackett (Torrent Indexer Aggregator)"

check_container_running "jackett"
check_network_mode "jackett" "gluetun"
check_http "http://${HOST_IP}:9117" "200"

log_info "Checking Jackett API..."
api_resp=$(curl -s --connect-timeout 10 --max-time 15 "http://${HOST_IP}:9117/api/v2.0/indexers/all/results/torznab/api" 2>/dev/null)
[ -n "$api_resp" ] && log_pass "Jackett API responds (requires API key for full data)" || log_fail "Jackett API returned empty response"

log_info "Checking Jackett API key configuration..."
if [ -d "$REPO_ROOT/jackett-data" ]; then
    api_key_file=$(find "$REPO_ROOT/jackett-data" -name "api.txt" -o -name "ApiKey.txt" 2>/dev/null | head -1)
    if [ -n "$api_key_file" ]; then
        api_key=$(cat "$api_key_file" 2>/dev/null | head -1)
        if [ -n "$api_key" ] && [ "${#api_key}" -gt 10 ]; then
            log_pass "Jackett API key configured (${api_key:0:4}...${api_key: -4})"
        else
            log_fail "Jackett API key file found but appears empty"
        fi
    else
        log_skip "Jackett API key file not found on disk"
    fi
else
    log_skip "Jackett data directory not found"
fi

log_info "Checking Jackett indexer configuration..."
# Jackett stores indexer configs in /config/Jackett/Indexers/
if [ -d "$REPO_ROOT/jackett-data" ]; then
    indexer_dir=$(find "$REPO_ROOT/jackett-data" -type d -name "Indexers" 2>/dev/null | head -1)
    if [ -z "$indexer_dir" ]; then
        # Alternative path: Jackett/Indexers/ under the config root
        indexer_dir=$(find "$REPO_ROOT/jackett-data" -name "*.json" -path "*/Indexers/*" 2>/dev/null | head -1 | xargs dirname 2>/dev/null)
    fi
    if [ -n "$indexer_dir" ] && [ -d "$indexer_dir" ]; then
        indexer_count=$(find "$indexer_dir" -name "*.json" -type f 2>/dev/null | wc -l)
        [ "$indexer_count" -gt 0 ] && log_pass "Jackett has $indexer_count configured indexers" || log_skip "Jackett indexer directory found but empty"
    else
        log_skip "Jackett indexer directory not found (may use SQLite DB — check via Jackett UI at :9117)"
    fi
else
    log_skip "Jackett data directory not found on host disk"
fi

log_info "Testing Jackett internet connectivity through VPN..."
docker_exec jackett curl -s --connect-timeout 10 --max-time 15 "https://www.google.com" -o /dev/null -w '%{http_code}' 2>/dev/null | grep -qE '^(200|301|302)' && log_pass "Jackett can reach internet through VPN" || log_skip "Could not verify Jackett internet access"

print_summary
