#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "adguardhome"
log_header "AdGuard Home (DNS + Ad Blocking)"

DNS_SERVER="${LOCAL_DNS_IP}"

check_container_running "adguardhome"

# AdGuard rewrites its config with renameio (temp file + rename, mode 0600), so
# as root every save left adguard/conf/AdGuardHome.yaml root:root 0600 and git
# could not even read the file git-crypt has to encrypt. uid 1000 keeps it
# user-owned; ./scripts/start-homelab.sh preflights the same invariant.
check_container_user "adguardhome" "1000:1000"

log_info "Testing DNS resolution (UDP)..."
check_dns "$DNS_SERVER" "google.com"

log_info "Testing DNS resolution (TCP)..."
tcp_result=$(dig +short +time=5 +tcp "@${DNS_SERVER}" "google.com" A 2>/dev/null | head -1)
[ -n "$tcp_result" ] && log_pass "DNS (TCP) google.com @ ${DNS_SERVER} → ${tcp_result}" || log_fail "DNS (TCP) google.com @ ${DNS_SERVER} — no response"

check_port "$DNS_SERVER" "53"
check_port_udp "$DNS_SERVER" "53"

log_info ""
log_info "--- Ad Blocking Verification ---"

log_info "Testing ad blocking: doubleclick.net..."
check_dns "$DNS_SERVER" "doubleclick.net" "0.0.0.0\|NXDOMAIN"

log_info "Testing ad blocking: google-analytics.com..."
check_dns "$DNS_SERVER" "google-analytics.com" "0.0.0.0\|NXDOMAIN"

log_info "Testing ad blocking: ads.google.com..."
ads_result=$(dig +short +time=5 "@${DNS_SERVER}" "ads.google.com" A 2>/dev/null | head -1)
echo "$ads_result" | grep -qE '0\.0\.0\.0|127\.0\.0\.1|^$' && log_pass "Ad blocked: ads.google.com → ${ads_result:-NXDOMAIN}" || log_fail "Ad NOT blocked: ads.google.com → ${ads_result}"

log_info "Testing non-ad domain: wikipedia.org..."
wiki_result=$(dig +short +time=5 "@${DNS_SERVER}" "wikipedia.org" A 2>/dev/null | head -1)
[ -n "$wiki_result" ] && ! echo "$wiki_result" | grep -q '0\.0\.0\.0' && log_pass "Non-ad resolves correctly: wikipedia.org → ${wiki_result}" || log_fail "Non-ad BLOCKED: wikipedia.org → ${wiki_result:-empty}"

# SECURITY.md N6: the dashboard (formerly 3002) is a Traefik router now, behind
# the LAN/WireGuard allowlist + basic auth. Only DNS stays host-published.
log_info "Verifying the dashboard is no longer host-published..."
check_no_published_ports "adguardhome" "53"
check_port_closed "$HOST_IP" "3002"

log_info "Verifying the dashboard is routed through Traefik..."
check_routed_through_traefik "adguardhome"
check_router "adguard.${ADMIN_DOMAIN}" 401

log_info "Checking setup wizard port 3001..."
wizard_status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "http://${HOST_IP}:3001" 2>/dev/null)
[ "$wizard_status" = "200" ] && log_fail "Setup wizard still exposed on port 3001" || log_pass "Setup wizard port 3001 not reachable (${wizard_status})"

log_info "Checking AdGuard stats API..."
# Queried from inside the container: AdGuard treats requests from its own
# loopback as allowed clients, while a request through Traefik is answered by
# the auth middleware (401) and never reaches /control/stats.
stats_body=$(docker_http_get adguardhome "http://127.0.0.1:80/control/stats")
if [ -n "$stats_body" ] && echo "$stats_body" | jq -e '.num_dns_queries != null' >/dev/null 2>&1; then
    log_pass "AdGuard stats API reachable (num_dns_queries=$(echo "$stats_body" | jq -r '.num_dns_queries'))"
else
    log_skip "AdGuard stats API not readable inside the container"
fi

check_file_exists "$REPO_ROOT/adguard/conf/AdGuardHome.yaml"

print_summary
