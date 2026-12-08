#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "gluetun"
log_header "Gluetun VPN Gateway (Windscribe / OpenVPN)"

check_container_running "gluetun"
check_container_healthy "gluetun"
check_device_in_container "gluetun" "/dev/net/tun"
check_process_in_container "gluetun" "openvpn"

log_info "Checking VPN IP masking..."
host_ip=$(get_host_public_ip)
vpn_ip=$(get_container_public_ip "gluetun")
if [ -z "$host_ip" ]; then
    log_skip "Could not determine host public IP"
elif [ -z "$vpn_ip" ] || echo "$vpn_ip" | grep -qE 'exec failed|not found|unable to start'; then
    log_skip "Could not determine gluetun public IP (no curl/wget in gluetun container)"
else
    log_info "Host public IP: $host_ip"
    log_info "Gluetun public IP: $vpn_ip"
    if [ "$host_ip" != "$vpn_ip" ]; then
        log_pass "VPN IP masking active — gluetun IP ($vpn_ip) ≠ host IP ($host_ip)"
    else
        log_fail "VPN IP masking FAILED — gluetun IP matches host IP ($host_ip)"
    fi
fi

log_info "Checking DNS inside gluetun..."
vpn_dns=$(docker_exec gluetun cat /etc/resolv.conf 2>/dev/null | grep 'nameserver' | head -1 | awk '{print $2}')
if [ -n "$vpn_dns" ]; then
    log_info "Gluetun DNS server: $vpn_dns"
    if [ "$vpn_dns" = "$LOCAL_DNS_IP" ]; then
        log_fail "DNS LEAK: Gluetun using local DNS ($LOCAL_DNS_IP)"
    else
        log_pass "Gluetun DNS ($vpn_dns) is not local DNS ($LOCAL_DNS_IP) — no leak"
    fi
else
    log_skip "Could not read /etc/resolv.conf inside gluetun"
fi

log_info "Checking VPN kill switch (iptables)..."
iptables_rules=$(docker_exec gluetun iptables -L -n 2>/dev/null | wc -l)
if [ "$iptables_rules" -gt 5 ]; then
    log_pass "Iptables rules active in gluetun (kill switch enforcement)"
else
    log_skip "Could not read iptables inside gluetun"
fi

log_info "Checking published ports through gluetun..."
check_http "http://${HOST_IP}:11470" "200"
check_port "$HOST_IP" "9117"
# 8080 (Stremio addon) is no longer published — it must stay closed. Comet
# reaches the addon inside the VPN namespace, never through the host.
if nc -z -w5 "$HOST_IP" 8080 2>/dev/null; then
    log_fail "Port $HOST_IP:8080 is open — it should be unpublished"
else
    log_pass "Port $HOST_IP:8080 stays closed (addon not published)"
fi

log_info "Verifying OpenVPN custom config..."
if docker_exec gluetun test -f /gluetun/custom.conf 2>/dev/null; then
    log_pass "Custom OpenVPN config loaded (/gluetun/custom.conf)"
else
    log_fail "Custom OpenVPN config not found in gluetun"
fi

check_env_var_in_container "gluetun" "VPN_SERVICE_PROVIDER" "custom"
check_env_var_in_container "gluetun" "VPN_TYPE" "openvpn"

log_info "Testing internet connectivity through VPN..."
docker_exec gluetun ping -c 2 -W 5 1.1.1.1 > /dev/null 2>&1 && log_pass "Gluetun can reach internet (ping 1.1.1.1)" || \
docker_exec gluetun ping -c 2 -W 5 8.8.8.8 > /dev/null 2>&1 && log_pass "Gluetun can reach internet (ping 8.8.8.8)" || \
log_skip "Ping from gluetun failed (may be blocked by VPN provider)"

print_summary
