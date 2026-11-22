#!/usr/bin/env bash
# firewall-docker-user.sh — Restrict LAN-only container ports at the host firewall.
#
# WHY THIS IS NEEDED
#   Docker publishes container ports (`ports:` in compose) by inserting its own
#   iptables rules into the FORWARD chain (the DOCKER / DOCKER-USER chains).
#   Those are evaluated BEFORE UFW's INPUT rules, so a "default deny incoming"
#   UFW policy does NOT protect any service with a `ports:` mapping — the port
#   stays reachable from the whole LAN, and from the WAN if the router forwards it.
#
#   DOCKER-USER is the chain Docker provides for user rules. This script hooks
#   the LAN-only ports into a small chain (HOMELAB-LAN-ONLY) that RETURNs for
#   localhost / LAN / WireGuard sources and DROPs everything else.
#
# DELIBERATELY NOT TOUCHED
#   80/tcp and 443/tcp (Traefik) and 51820/udp (WireGuard) are the intended
#   public entrypoints and are left alone.
#
# Usage:
#   sudo ./firewall-docker-user.sh              # apply the rules now
#   ./firewall-docker-user.sh --dry-run         # print the rules, change nothing
#   sudo ./firewall-docker-user.sh --install    # apply + persist at boot (systemd)
#   sudo ./firewall-docker-user.sh --remove     # remove rules and the unit
#   sudo ./firewall-docker-user.sh --status     # show the rules currently loaded
#
# Override the allowed source ranges (e.g. a different LAN) with:
#   sudo HOMELAB_ALLOWED_NETS="127.0.0.1/32 10.0.0.0/8" ./firewall-docker-user.sh
#
# Requires: iptables; root for anything except --dry-run / --help.

set -euo pipefail

CHAIN="HOMELAB-LAN-ONLY"
DNS_CHAIN="HOMELAB-DNS"
UNIT="homelab-docker-firewall.service"
UNIT_PATH="/etc/systemd/system/${UNIT}"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# LAN-only admin ports: reachable from localhost / LAN / WireGuard, never the WAN.
# Keep in sync with the `ports:` mappings in the split compose files.
# The admin UIs no longer appear here: Portainer (9000), Komga (8081), the
# AdGuard dashboard (3002) and the wg-easy UI (51821) are Traefik routers on
# subdomains of ${DOMAIN} with their own ipallowlist, and AdGuard's setup
# wizard (3001) is unpublished. 80/443 are public on purpose (Traefik).
LAN_ONLY_TCP=(3005 9090 9117 11470)
LAN_ONLY_UDP=()

# Sources allowed to reach the LAN-only ports (localhost, LAN, WireGuard).
read -r -a ALLOWED_NETS <<<"${HOMELAB_ALLOWED_NETS:-127.0.0.1/32 192.168.0.0/16 10.8.0.0/24}"

# DNS (AdGuard, 53) is handled separately: it must ALSO be reachable from the
# Docker networks, because containers resolve external names through the
# published :53 port and that traffic arrives from 172.16.0.0/12 (docker
# bridge/gateway). Blocking it breaks container DNS — and with it Traefik's
# plugin download, which takes the entire proxy down.
DNS_TCP=(53)
DNS_UDP=(53)
DNS_ALLOWED_NETS=("${ALLOWED_NETS[@]}" 172.16.0.0/12)

TCP_LIST="$(IFS=,; echo "${LAN_ONLY_TCP[*]}")"
UDP_LIST="$(IFS=,; echo "${LAN_ONLY_UDP[*]}")"
DNS_TCP_LIST="$(IFS=,; echo "${DNS_TCP[*]}")"
DNS_UDP_LIST="$(IFS=,; echo "${DNS_UDP[*]}")"

MODE="apply"
case "${1:-}" in
  --dry-run) MODE="dry" ;;
  --install) MODE="install" ;;
  --remove)  MODE="remove" ;;
  --status)  MODE="status" ;;
  -h|--help) sed -n '2,32p' "$SELF"; exit 0 ;;
  "")        ;;
  *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
esac

log() { printf '%s\n' "$*"; }

run() {
  if [[ "$MODE" == "dry" ]]; then
    log "  $*"
  else
    "$@"
  fi
}

need_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "ERROR: run as root (sudo)." >&2; exit 1; }; }
have_docker_user() { iptables -S DOCKER-USER >/dev/null 2>&1; }

# Delete every DOCKER-USER rule that jumps into our chain (idempotent re-runs).
remove_hooks() {
  if [[ "$MODE" == "dry" ]]; then
    log "  (would delete any existing DOCKER-USER rules jumping to ${CHAIN}/${DNS_CHAIN})"
    return 0
  fi
  have_docker_user || return 0
  local rule
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    # shellcheck disable=SC2086
    run iptables -D DOCKER-USER $rule
  done < <(iptables -S DOCKER-USER | grep -E -- "-j (${CHAIN}|${DNS_CHAIN})" | sed 's/^-A DOCKER-USER //')
}

build_chain() {
  local name="$1"; shift
  run iptables -N "$name" 2>/dev/null || true
  run iptables -F "$name"
  local net
  for net in "$@"; do
    run iptables -A "$name" -s "$net" -j RETURN
  done
  run iptables -A "$name" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  run iptables -A "$name" -j DROP
}

apply_rules() {
  if [[ "$MODE" != "dry" ]] && ! have_docker_user; then
    echo "ERROR: the DOCKER-USER chain does not exist — is Docker running?" >&2
    exit 1
  fi
  remove_hooks
  build_chain "$CHAIN" "${ALLOWED_NETS[@]}"
  build_chain "$DNS_CHAIN" "${DNS_ALLOWED_NETS[@]}"
  if [[ ${#LAN_ONLY_TCP[@]} -gt 0 ]]; then
    local port
    for port in "${LAN_ONLY_TCP[@]}"; do
      run iptables -I DOCKER-USER -p tcp -m conntrack --ctorigdstport "$port" -j "$CHAIN"
    done
  fi
  if [[ ${#LAN_ONLY_UDP[@]} -gt 0 ]]; then
    local port
    for port in "${LAN_ONLY_UDP[@]}"; do
      run iptables -I DOCKER-USER -p udp -m conntrack --ctorigdstport "$port" -j "$CHAIN"
    done
  fi
  for port in "${DNS_UDP[@]}"; do
    run iptables -I DOCKER-USER -p udp -m conntrack --ctorigdstport "$port" -j "$DNS_CHAIN"
  done
  for port in "${DNS_TCP[@]}"; do
    run iptables -I DOCKER-USER -p tcp -m conntrack --ctorigdstport "$port" -j "$DNS_CHAIN"
  done
}

remove_all() {
  remove_hooks
  run iptables -F "$CHAIN" 2>/dev/null || true
  run iptables -X "$CHAIN" 2>/dev/null || true
  run iptables -F "$DNS_CHAIN" 2>/dev/null || true
  run iptables -X "$DNS_CHAIN" 2>/dev/null || true
}

install_unit() {
  cat > "$UNIT_PATH" <<EOF
[Unit]
Description=Restrict LAN-only container ports at the host firewall (DOCKER-USER)
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$UNIT"
}

log "=== host firewall: LAN-only container ports ==="
log "  chain:        ${CHAIN}"
log "  allowed from: ${ALLOWED_NETS[*]}"
log "  TCP ports:    ${TCP_LIST}"
log "  UDP ports:    ${UDP_LIST}"
log "  DNS chain:    ${DNS_CHAIN} (53 tcp/udp; also from ${DNS_ALLOWED_NETS[*]})"
log ""

case "$MODE" in
  dry)
    log "[dry-run] would run:"
    apply_rules
    log ""
    log "[dry-run] no changes made."
    ;;
  apply)
    need_root
    apply_rules
    log "✅ rules applied."
    log "   Verify: iptables -S DOCKER-USER | grep ${CHAIN}"
    ;;
  install)
    need_root
    apply_rules
    install_unit
    log "✅ rules applied and persisted via ${UNIT}."
    ;;
  remove)
    need_root
    if [[ -f "$UNIT_PATH" ]]; then
      systemctl disable --now "$UNIT" 2>/dev/null || true
      rm -f "$UNIT_PATH"
      systemctl daemon-reload
      log "Removed ${UNIT}."
    fi
    remove_all
    log "✅ rules removed."
    ;;
  status)
    need_root
    echo "--- DOCKER-USER (${CHAIN} / ${DNS_CHAIN} hooks) ---"
    iptables -S DOCKER-USER | grep -E -- "${CHAIN}|${DNS_CHAIN}" || echo "  (none)"
    echo "--- ${CHAIN} ---"
    iptables -S "$CHAIN" 2>/dev/null || echo "  (chain not present)"
    echo "--- ${DNS_CHAIN} ---"
    iptables -S "$DNS_CHAIN" 2>/dev/null || echo "  (chain not present)"
    ;;
esac
