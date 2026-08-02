#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "duckdns"
log_header "DuckDNS Dynamic DNS"

check_container_running "duckdns"

log_info "Checking DuckDNS update logs..."
logs=$(docker logs duckdns --since 10m 2>&1)
echo "$logs" | grep -qi 'OK\|success\|updated' && log_pass "DuckDNS recent update successful" || \
{ echo "$logs" | grep -qi 'KO\|error\|failed' && log_fail "DuckDNS recent update FAILED" || log_skip "DuckDNS no recent update in logs (last 10 min)"; }

log_info "Verifying ${DOMAIN} resolves to current public IP..."
host_ip=$(get_host_public_ip)
dns_ip=$(dig +short "${DOMAIN}" 2>/dev/null | tail -1)
if [ -z "$host_ip" ]; then
    log_skip "Could not determine host public IP"
elif [ -z "$dns_ip" ]; then
    log_fail "DNS resolution for ${DOMAIN} returned no result"
elif echo "$dns_ip" | grep -qE '^(10\.|172\.1[6-9]\.|172\.2[0-9]\.|172\.3[0-1]\.|192\.168\.|127\.)'; then
    log_skip "DNS ${DOMAIN} → ${dns_ip} (private IP — local DNS, expected on LAN)"
elif [ "$host_ip" = "$dns_ip" ]; then
    log_pass "DNS ${DOMAIN} → ${dns_ip} matches host IP ${host_ip}"
else
    log_fail "DNS mismatch: ${DOMAIN} → ${dns_ip}, host IP = ${host_ip}"
fi

if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "DuckDNS SUBDOMAINS check — Docker checks disabled"
elif docker_cmd inspect -f '{{range .Config.Env}}{{println .}}{{end}}' duckdns 2>/dev/null | grep -q SUBDOMAINS; then
    log_pass "DuckDNS SUBDOMAINS configured"
else
    log_skip "DuckDNS SUBDOMAINS not verified (inspect may have failed)"
fi

print_summary
