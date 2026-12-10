#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "wireguard"
log_header "WireGuard VPN (wg-easy)"

check_container_running "wg-easy"
check_port_udp "$HOST_IP" "51820"

# SECURITY.md N3: the admin UI used to be published on :51821. It is a Traefik
# router now; only the tunnel itself stays host-published (Traefik cannot proxy
# WireGuard UDP).
log_info "Verifying the admin UI is no longer host-published..."
check_no_published_ports "wg-easy" "51820"
check_port_closed "127.0.0.1" "51821"

log_info "Verifying the admin UI is routed through Traefik..."
check_routed_through_traefik "wg-easy"
# 401 is the wanted answer (shared basic auth in front of wg-easy's login);
# check_router keeps the request LAN-sourced so the ipallowlist does not answer.
check_router "wg.${ADMIN_DOMAIN}" 401

check_file_exists "$REPO_ROOT/wireguard/wg0.conf"
check_file_exists "$REPO_ROOT/wireguard/wg0.json"

if [ -f "$REPO_ROOT/wireguard/wg0.conf" ]; then
    grep -q 'PrivateKey' "$REPO_ROOT/wireguard/wg0.conf" 2>/dev/null && log_pass "WireGuard config contains PrivateKey" || log_fail "WireGuard config missing PrivateKey"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "WireGuard subnet check — container checks disabled (remote mode)"
elif docker_cmd exec wg-easy cat /etc/wireguard/wg0.conf 2>/dev/null | grep -q '10.8.0'; then
    log_pass "WireGuard subnet 10.8.0.x configured"
else
    log_fail "WireGuard subnet not readable inside 'wg-easy' — is the container running? (docker logs wg-easy)"
fi

if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "WireGuard interface check — container checks disabled (remote mode)"
elif docker_cmd exec wg-easy ip link show wg0 2>/dev/null | grep -q 'UP'; then
    log_pass "WireGuard interface wg0 is UP"
else
    # A missing/failed wg0 is the crash-loop signature (e.g. wg-quick's
    # PostUp iptables rule failing), so this must FAIL, not skip — skipping
    # made a dead tunnel look healthy.
    log_fail "WireGuard interface wg0 is not UP inside 'wg-easy' — see docker logs wg-easy"
fi

check_env_var_in_container "wg-easy" "WG_DEFAULT_DNS" "$LOCAL_DNS_IP"

# The tunnel being up is not enough: wg-easy forwards the client's DNS and HTTPS
# to the HOST's LAN address, and that traffic is filtered by UFW's INPUT chain
# (same-bridge traffic is never DNATed, so DOCKER-USER never sees it). A missing
# rule looks like "site can't be reached" on the client while `wg show` reports a
# healthy handshake — see AGENTS.md and firewall-docker-user.sh "PART 2".
log_info "Verifying UFW lets the tunnel reach the host (${LOCAL_DNS_IP}:53, :443)..."
if ! command -v ufw >/dev/null 2>&1; then
    log_skip "ufw not installed — no container -> host INPUT rules needed"
elif ! ufw_status=$(sudo -n ufw status 2>/dev/null); then
    log_skip "UFW rules — 'sudo -n ufw status' unavailable (needs NOPASSWD sudo)"
elif printf '%s\n' "$ufw_status" | grep -q '^Status: inactive'; then
    log_skip "ufw is inactive — INPUT is open, no rule needed"
elif ! ufw_input=$(sudo -n iptables -S ufw-user-input 2>/dev/null); then
    log_skip "UFW INPUT rules — 'sudo -n iptables -S ufw-user-input' unavailable"
else
    # Assert against ufw-user-input, the chain that actually filters the
    # packets: 'ufw status' prints a destination-scoped rule as
    # "<dst> <port>/<proto>" (address first, "on" is only for interfaces —
    # ufw/backend_iptables.py get_status()), so grepping the status table is
    # how a live rule gets misreported as missing.
    for spec in 53/tcp 53/udp 443/tcp; do
        port="${spec%/*}"
        proto="${spec#*/}"
        if printf '%s\n' "$ufw_input" \
            | grep -F -- "-s 172.16.0.0/12" \
            | grep -F -- "-d ${LOCAL_DNS_IP}" \
            | grep -F -- "-p ${proto} " \
            | grep -Eq -- "--dport ${port}( |\$)"; then
            log_pass "UFW allows Docker -> ${LOCAL_DNS_IP} ${spec} (WireGuard path)"
        else
            log_fail "UFW blocks Docker -> ${LOCAL_DNS_IP} ${spec} — run: sudo ./scripts/firewall-docker-user.sh --install-system"
        fi
    done
fi

if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "WireGuard capability checks — Docker checks disabled (remote mode)"
else
    caps=$(docker_cmd inspect -f '{{range .HostConfig.CapAdd}}{{.}} {{end}}' wg-easy 2>/dev/null)
    echo "$caps" | grep -q 'NET_ADMIN' && log_pass "WireGuard has NET_ADMIN capability" || log_fail "WireGuard missing NET_ADMIN capability"

    # The image's `iptables` is iptables-legacy, which issues its table queries
    # over an AF_INET SOCK_RAW socket, so NET_RAW is required for the PostUp
    # NAT rules even though only NET_ADMIN looks sufficient. Without it the log
    # shows "can't initialize iptables table `nat': Permission denied" and the
    # container crash-loops.
    echo "$caps" | grep -q 'NET_RAW' && log_pass "WireGuard has NET_RAW capability (legacy iptables raw socket)" || log_fail "WireGuard missing NET_RAW — legacy iptables cannot open its raw socket, wg-quick will fail"
    echo "$caps" | grep -q 'DAC_OVERRIDE' && log_pass "WireGuard has DAC_OVERRIDE capability (./wireguard is user-owned 0700)" || log_fail "WireGuard missing DAC_OVERRIDE — it cannot rewrite ./wireguard/wg0.conf"

    # SECURITY.md W1: SYS_MODULE permits init_module(), i.e. arbitrary kernel
    # code. The kernel autoloads wireguard when the wg0 link is created, and
    # v14's source never calls modprobe (it does not even mount /lib/modules).
    if echo "$caps" | grep -q 'SYS_MODULE'; then
        log_fail "WireGuard still has SYS_MODULE — drop it in docker-compose.vpn.yml (SECURITY.md W1)"
    else
        log_pass "WireGuard does not have SYS_MODULE"
    fi

    # SECURITY.md W2: keep only the caps the container needs (NET_ADMIN for
    # wg-quick/iptables, DAC_OVERRIDE because ./wireguard is user-owned 0700)
    # and refuse privilege transitions through setuid binaries.
    capdrop=$(docker_cmd inspect -f '{{range .HostConfig.CapDrop}}{{.}} {{end}}' wg-easy 2>/dev/null)
    echo "$capdrop" | grep -q 'ALL' && log_pass "WireGuard drops all other capabilities (cap_drop: ALL)" || log_fail "WireGuard has no cap_drop: ALL (SECURITY.md W2)"
    secopt=$(docker_cmd inspect -f '{{range .HostConfig.SecurityOpt}}{{.}} {{end}}' wg-easy 2>/dev/null)
    echo "$secopt" | grep -q 'no-new-privileges' && log_pass "WireGuard runs with no-new-privileges" || log_fail "WireGuard runs without no-new-privileges (SECURITY.md W2)"

    # The image must stay pinned to v14: v15 deletes every WG_* variable, so a
    # floating :latest would come back without WG_HOST/PASSWORD_HASH yet still
    # publish 51820/udp (SECURITY.md W2/H2).
    image=$(docker_cmd inspect -f '{{.Config.Image}}' wg-easy 2>/dev/null)
    case "$image" in
        *:14|*:14.*) log_pass "wg-easy image is pinned ($image)" ;;
        *)           log_fail "wg-easy image is not pinned to v14 ($image) — see SECURITY.md W2" ;;
    esac
fi

print_summary
