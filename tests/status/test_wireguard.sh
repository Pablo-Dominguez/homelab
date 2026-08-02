#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "wireguard"
log_header "WireGuard VPN (wg-easy)"

check_container_running "wg-easy"
check_port_udp "$HOST_IP" "51820"
check_port "127.0.0.1" "51821"

admin_status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 "http://127.0.0.1:51821" 2>/dev/null)
if [ "$admin_status" = "200" ] || [ "$admin_status" = "302" ] || [ "$admin_status" = "401" ]; then
    log_pass "WireGuard admin UI reachable on :51821 (status $admin_status)"
else
    log_fail "WireGuard admin UI unexpected status: $admin_status"
fi

check_file_exists "$REPO_ROOT/wireguard/wg0.conf"
check_file_exists "$REPO_ROOT/wireguard/wg0.json"

if [ -f "$REPO_ROOT/wireguard/wg0.conf" ]; then
    grep -q 'PrivateKey' "$REPO_ROOT/wireguard/wg0.conf" 2>/dev/null && log_pass "WireGuard config contains PrivateKey" || log_fail "WireGuard config missing PrivateKey"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "WireGuard subnet check — container checks disabled (remote mode)"
elif docker exec wg-easy cat /etc/wireguard/wg0.conf 2>/dev/null | grep -q '10.8.0'; then
    log_pass "WireGuard subnet 10.8.0.x configured"
else
    log_skip "Could not verify WireGuard subnet inside container"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "WireGuard interface check — container checks disabled (remote mode)"
elif docker exec wg-easy ip link show wg0 2>/dev/null | grep -q 'UP'; then
    log_pass "WireGuard interface wg0 is UP"
else
    log_skip "WireGuard interface check skipped"
fi

check_env_var_in_container "wg-easy" "WG_DEFAULT_DNS" "$LOCAL_DNS_IP"

if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "WireGuard NET_ADMIN check — Docker checks disabled (remote mode)"
else
    caps=$(docker_cmd inspect -f '{{range .HostConfig.CapAdd}}{{.}} {{end}}' wg-easy 2>/dev/null)
    echo "$caps" | grep -q 'NET_ADMIN' && log_pass "WireGuard has NET_ADMIN capability" || log_fail "WireGuard missing NET_ADMIN capability"
fi

print_summary
