#!/usr/bin/env bash
# firewall-docker-user.sh — Fix the two places where Docker and the host
# firewall meet: LAN-only container ports (FORWARD / DOCKER-USER) and
# container -> host published ports (INPUT / UFW).
#
# WHY PART 1 IS NEEDED (LAN-only container ports, DOCKER-USER)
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
# WHY PART 2 IS NEEDED (container -> host, INPUT)
#   DOCKER-USER only sees FORWARD traffic. A container that talks to the HOST's
#   own LAN address (192.168.1.100 here) is not forwarded: the packet arrives on
#   the very bridge its DNAT rule belongs to, so Docker's
#   `-A DOCKER -i br-<net> -j RETURN` skips the DNAT and the packet is delivered
#   locally, i.e. filtered by UFW's INPUT chain. With `DEFAULT_INPUT_POLICY=DROP`
#   every such packet is dropped, which broke:
#     * WireGuard clients — wg-easy (172.22.0.6) forwards the client's DNS query
#       to AdGuard (192.168.1.100:53) and its HTTPS to Traefik (:443). Both were
#       dropped, so the phone showed "site can't be reached" while the tunnel
#       itself was up: [UFW BLOCK] IN=br-... SRC=172.22.0.6 DST=192.168.1.100
#       PROTO=UDP DPT=53 (2026-11-23 21:20).
#     * every container on the proxy bridge — /etc/docker/daemon.json sets
#       `dns: ["192.168.1.100","1.1.1.1"]`, so each lookup was dropped and then
#       silently fell back to 1.1.1.1, bypassing AdGuard filtering altogether.
#   These rules go through `ufw allow` and not raw iptables: ufw owns the INPUT
#   chain and `ufw reload` rebuilds it (wiping hand-inserted rules), while
#   `ufw allow` is stored in /etc/ufw/user.rules and therefore persists by
#   itself — no systemd ordering against ufw.service is needed.
#
# DELIBERATELY NOT TOUCHED
#   80/tcp and 443/tcp (Traefik) and 51820/udp (WireGuard) are the intended
#   public entrypoints and are left alone.
#
# Usage:
#   sudo ./scripts/firewall-docker-user.sh                   # apply the rules now
#   ./scripts/firewall-docker-user.sh --dry-run              # print the rules, change nothing
#   sudo ./scripts/firewall-docker-user.sh --install-system  # RECOMMENDED: deploy a root-owned
#                                                    # copy + persist it (systemd)
#   sudo ./scripts/firewall-docker-user.sh --install         # persist THIS file as-is (dev only)
#   sudo ./scripts/firewall-docker-user.sh --remove          # remove rules, unit and deployed copy
#   sudo ./scripts/firewall-docker-user.sh --status          # rules + what the unit executes
#
# DEPLOYMENT — why there are two copies of this file
#   systemd executes this script as root on every boot. A file that an unprivileged user can
#   write must never be executed by root: whoever can edit it decides what root
#   runs at the next boot or `systemctl restart` — a privilege escalation path
#   that needs no sudo at all. The repo lives in a user-owned directory, so the
#   repo copy stays user-writable no matter who owns the file (a writable
#   *directory* is enough to replace a root-owned file in it).
#
#   `--install-system` therefore copies this script to a root-owned location
#   (/usr/local/sbin/homelab-firewall, root:root 0755, in a root-owned
#   directory) and points the systemd unit at THAT copy. The repo copy stays
#   the thing you edit; the deployed copy is what root runs. After editing,
#   redeploy with one command:
#       sudo ./scripts/firewall-docker-user.sh --install-system
#   `--status` reports when the deployed copy differs from the repo one, and
#   `--install` (which keeps the unit on the repo path) only exists for the
#   case where you cannot deploy a copy — it prints the escalation warning.
#
#   The unit also pins HOMELAB_HOST_IP (detected once, at install time) and
#   pulls in network-online.target, so a slow boot cannot make the host IP
#   detection fail and leave the machine with no firewall hooks at all.
#   Re-run --install-system if the host's LAN address changes; --status warns
#   when the pinned address and the detected one disagree.
#
# Override the allowed source ranges (e.g. a different LAN) with:
#   sudo HOMELAB_ALLOWED_NETS="127.0.0.1/32 10.0.0.0/8" ./scripts/firewall-docker-user.sh
# Override the host address the containers talk to (auto-detected from the
# default route) or the Docker source range with:
#   sudo HOMELAB_HOST_IP=192.168.1.100 HOMELAB_DOCKER_INPUT_NET=172.16.0.0/12 ./scripts/firewall-docker-user.sh
#
# Requires: iptables + ufw; root for anything except --dry-run / --help.

set -euo pipefail

CHAIN="HOMELAB-LAN-ONLY"
DNS_CHAIN="HOMELAB-DNS"
UNIT="homelab-docker-firewall.service"
UNIT_PATH="/etc/systemd/system/${UNIT}"
# Root-owned copy of this script; the systemd unit executes this, never $SELF.
SYSTEM_PATH="/usr/local/sbin/homelab-firewall"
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

# ---------------------------------------------------------------------------
# PART 2: container -> host published ports (INPUT, managed through ufw)
# ---------------------------------------------------------------------------
# Source: Docker's bridge/gateway ranges (docker0, br-*, veth peers). This is
# already the range every Traefik `ipallowlist` trusts, so nothing new is
# exposed at the HTTP layer.
DOCKER_INPUT_NET="${HOMELAB_DOCKER_INPUT_NET:-172.16.0.0/12}"

# Destination: the host's LAN address, which is what AdGuard rewrites
# (*.duckdns.org -> 192.168.1.100) and what a WireGuard client therefore talks
# to. Auto-detected from the default route unless overridden.
detect_host_ip() {
  local ip
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null \
    | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')"
  [[ -n "$ip" ]] || ip="$(hostname -I 2>/dev/null | awk '{ print $1 }')"
  printf '%s' "$ip"
}
HOST_IP="${HOMELAB_HOST_IP:-$(detect_host_ip)}"
[[ -n "$HOST_IP" ]] || { echo "ERROR: cannot determine the host IP; set HOMELAB_HOST_IP." >&2; exit 1; }

# Ports a container may reach on the host address:
#   53   AdGuard DNS — required (see PART 2 above)
#   80/443 Traefik — every routed service, incl. the Stremio API and Nextcloud
#   LAN_ONLY_TCP — documented as "reachable from localhost / LAN / WireGuard";
#                  through the tunnel the client hits the host address, so the
#                  same INPUT path applies
INPUT_TCP=("${LAN_ONLY_TCP[@]}" 80 443)
INPUT_UDP=("${LAN_ONLY_UDP[@]}")

join_ports() { local IFS=,; echo "$*"; }
TCP_LIST="$(join_ports "${LAN_ONLY_TCP[@]}")"
UDP_LIST="$(join_ports "${LAN_ONLY_UDP[@]}")"
INPUT_TCP_LIST="$(join_ports "${DNS_TCP[@]}" "${INPUT_TCP[@]}")"
INPUT_UDP_LIST="$(join_ports "${DNS_UDP[@]}" "${INPUT_UDP[@]}")"

MODE="apply"
case "${1:-}" in
  --dry-run) MODE="dry" ;;
  --install) MODE="install" ;;
  --install-system) MODE="install-system" ;;
  --remove)  MODE="remove" ;;
  --status)  MODE="status" ;;
  -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SELF"; exit 0 ;;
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

# --- PART 2: ufw INPUT rules (container -> host address) --------------------
ufw_active() {
  command -v ufw >/dev/null 2>&1 || return 1
  ufw status 2>/dev/null | grep -qx 'Status: active'
}

# Every managed rule as "<proto> <port>", DNS first.
input_specs() {
  local proto port
  for port in "${DNS_TCP[@]}" "${INPUT_TCP[@]}"; do printf 'tcp %s\n' "$port"; done
  for port in "${DNS_UDP[@]}" "${INPUT_UDP[@]}"; do printf 'udp %s\n' "$port"; done
}

# Idempotent: ufw itself skips a rule that already exists.
apply_input_allows() {
  if [[ "$MODE" != "dry" ]] && ! ufw_active; then
    log "  (ufw is not installed or not active — INPUT does not filter"
    log "   container->host traffic, so no rule is needed; skipped)"
    return 0
  fi
  local proto port
  while read -r proto port; do
    run ufw allow from "$DOCKER_INPUT_NET" to "$HOST_IP" port "$port" proto "$proto"
  done < <(input_specs)
}

remove_input_allows() {
  if [[ "$MODE" != "dry" ]] && ! ufw_active; then
    return 0
  fi
  local proto port
  while read -r proto port; do
    # Already-absent rules make ufw exit 1; that is not an error here.
    run ufw --force delete allow from "$DOCKER_INPUT_NET" to "$HOST_IP" port "$port" proto "$proto" || true
  done < <(input_specs)
}

# Is <proto>/<port> present in the chain that actually filters the packets?
# Check the kernel ruleset, not 'ufw status': ufw renders a destination-scoped
# rule as "<dst> <port>/<proto>" (the ADDRESS comes first, and "on" is only
# used for interfaces — ufw/backend_iptables.py get_status()), so grepping for
# "53/tcp on 192.168.1.100" reports every live rule as missing.
input_rule_running() {
  iptables -S ufw-user-input 2>/dev/null \
    | grep -F -- "-s ${DOCKER_INPUT_NET}" \
    | grep -F -- "-d ${HOST_IP}" \
    | grep -F -- "-p ${1} " \
    | grep -Eq -- "--dport ${2}( |\$)"
}

# Same rule in the saved config, which is what survives a reboot/reload
# ('ufw show added' prints full syntax: "ufw allow from <src> to <dst> port
# <port> proto <proto>"). Loose, order-independent matching on purpose.
input_rule_saved() {
  local line
  while IFS= read -r line; do
    case "$line" in
      *"from ${DOCKER_INPUT_NET}"*"to ${HOST_IP}"*"port ${2}"*"proto ${1}"*)
        return 0 ;;
    esac
  done < <(ufw show added 2>/dev/null)
  return 1
}

show_input_allows() {
  log "--- ufw INPUT: ${DOCKER_INPUT_NET} -> ${HOST_IP} ---"
  if ! ufw_active; then
    log "  (ufw not active — INPUT does not filter container->host, no rule needed)"
    return 0
  fi
  local proto port
  while read -r proto port; do
    if input_rule_running "$proto" "$port"; then
      if input_rule_saved "$proto" "$port"; then
        log "  ${port}/${proto}  ALLOW from ${DOCKER_INPUT_NET}  ✅ active (in ufw-user-input, saved in ufw)"
      else
        log "  ${port}/${proto}  ALLOW from ${DOCKER_INPUT_NET}  ⚠️ active but NOT saved — 'ufw reload' drops it; re-run: sudo ${0} --install-system"
      fi
    elif input_rule_saved "$proto" "$port"; then
      log "  ${port}/${proto}  ALLOW from ${DOCKER_INPUT_NET}  ⚠️ saved but not loaded — run: ufw reload"
    else
      log "  ${port}/${proto}  ALLOW from ${DOCKER_INPUT_NET}  ❌ missing — run: sudo ${0} --install-system"
    fi
  done < <(input_specs)

  # Print ufw's own rendering too, so a future formatting change is visible
  # instead of silently turning into a false "missing".
  local listed
  listed="$(ufw status 2>/dev/null | grep -F -- "${HOST_IP}" || true)"
  if [[ -n "$listed" ]]; then
    log "  (as ufw prints them — note the address comes before the port)"
    printf '%s\n' "$listed" | sed 's/^/    /'
  fi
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
  apply_input_allows

  # 'ufw allow' succeeds even when it decides nothing changed, so verify against
  # the running chain — a silent no-op must not be reported as "applied".
  if [[ "$MODE" != "dry" ]] && ufw_active; then
    local missing=0 proto port
    while read -r proto port; do
      input_rule_running "$proto" "$port" || missing=$((missing + 1))
    done < <(input_specs)
    if [[ "$missing" -gt 0 ]]; then
      echo "WARNING: ${missing} ufw INPUT rule(s) are not in ufw-user-input — inspect with: sudo ${0} --status" >&2
    fi
  fi
}

remove_all() {
  remove_hooks
  run iptables -F "$CHAIN" 2>/dev/null || true
  run iptables -X "$CHAIN" 2>/dev/null || true
  run iptables -F "$DNS_CHAIN" 2>/dev/null || true
  run iptables -X "$DNS_CHAIN" 2>/dev/null || true
  remove_input_allows
}

# Deploy this script where root can execute it without an unprivileged user being able to
# change it. install(1) writes a temp file and renames it, so the unit never
# sees a half-written script.
install_system_copy() {
  local dir; dir="$(dirname "$SYSTEM_PATH")"
  [[ -d "$dir" ]] || run install -d -m 0755 -o root -g root "$dir"
  run install -m 0755 -o root -g root "$SELF" "$SYSTEM_PATH"
  log "  deployed: ${SYSTEM_PATH} (root:root 0755, from ${SELF})"
}

# $1 = what ExecStart should be: SYSTEM_PATH for --install-system, $SELF for
# the dev-only --install. HOMELAB_HOST_IP is pinned at install time so a slow
# network at boot cannot make detect_host_ip fail and skip the whole ruleset.
install_unit() {
  local target="$1"
  cat > "$UNIT_PATH" <<EOF
[Unit]
Description=Homelab Docker/host firewall rules (DOCKER-USER + ufw INPUT)
# deployed-from: ${SELF}
Wants=network-online.target
After=docker.service network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=HOMELAB_HOST_IP=${HOST_IP}
ExecStart=${target}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$UNIT"
  # restart, not start: an active oneshot keeps its old ExecStart until it is
  # restarted, so re-installing after an edit would otherwise look successful
  # while the unit still executed the previous file.
  systemctl restart "$UNIT"
}

# --status: what does the unit actually execute, and can a normal user change
# it? This is the U5 check — a root-executed file in a user-writable tree is a
# privilege escalation that needs no sudo.
show_unit_state() {
  log "--- systemd unit: ${UNIT} ---"
  if [[ ! -f "$UNIT_PATH" ]]; then
    log "  ❌ not installed — run: sudo ${0} --install-system"
    return 0
  fi
  local exec_path pinned deployed_from owner mode now
  exec_path="$(sed -n 's/^ExecStart=//p' "$UNIT_PATH")"
  pinned="$(sed -n 's/^Environment=HOMELAB_HOST_IP=//p' "$UNIT_PATH")"
  deployed_from="$(sed -n 's/^# deployed-from: //p' "$UNIT_PATH")"
  log "  file:       ${UNIT_PATH}"
  log "  ExecStart:  ${exec_path:-<unset>}"
  log "  state:      $(systemctl is-enabled "$UNIT" 2>/dev/null || true) / $(systemctl is-active "$UNIT" 2>/dev/null || true)"

  if [[ -n "$exec_path" && -f "$exec_path" ]]; then
    owner="$(stat -c '%U:%G' "$exec_path")"
    mode="$(stat -c '%a' "$exec_path")"
    log "  running:    ${exec_path} (${owner} ${mode})"
    if [[ "${owner%%:*}" != "root" ]]; then
      log "  ⚠️  root executes a file owned by ${owner%%:*} — that account decides what root runs; fix: sudo ${0} --install-system"
    elif (( (8#${mode} & 8#022) != 0 )); then
      log "  ⚠️  root executes a group/world-writable file (mode ${mode}); fix: sudo ${0} --install-system"
    else
      log "  ✅ root-owned, not group/world-writable"
    fi
    if [[ "$exec_path" == "$SYSTEM_PATH" && -n "$deployed_from" ]]; then
      if [[ -f "$deployed_from" ]]; then
        if cmp -s "$deployed_from" "$exec_path"; then
          log "  ✅ deployed copy matches ${deployed_from}"
        else
          log "  ⚠️  deployed copy differs from ${deployed_from} — redeploy: sudo ${0} --install-system"
        fi
      else
        log "  (deployed-from ${deployed_from} no longer exists)"
      fi
    fi
  else
    log "  ❌ ${exec_path:-ExecStart} does not exist — the unit fails and the host runs with NO firewall hooks"
  fi

  now="$(detect_host_ip)"
  if [[ -n "$pinned" && -n "$now" && "$pinned" != "$now" ]]; then
    log "  ⚠️  pinned HOMELAB_HOST_IP=${pinned} but this host is ${now} — re-run: sudo ${0} --install-system"
  elif [[ -n "$pinned" ]]; then
    log "  ✅ pinned HOMELAB_HOST_IP=${pinned} matches this host"
  else
    log "  (no HOMELAB_HOST_IP pinned — the script will auto-detect it at boot)"
  fi
}

log "=== host firewall: Docker container ports ==="
log "  part 1 (DOCKER-USER):"
log "    chain:        ${CHAIN}"
log "    allowed from: ${ALLOWED_NETS[*]}"
log "    TCP ports:    ${TCP_LIST}"
log "    UDP ports:    ${UDP_LIST}"
log "    DNS chain:    ${DNS_CHAIN} (53 tcp/udp; also from ${DNS_ALLOWED_NETS[*]})"
log "  part 2 (ufw INPUT):"
log "    source:       ${DOCKER_INPUT_NET}"
log "    destination:  ${HOST_IP}"
log "    TCP ports:    ${INPUT_TCP_LIST}"
log "    UDP ports:    ${INPUT_UDP_LIST}"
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
    log "   Verify: ufw status | grep '${HOST_IP}'"
    ;;
  install)
    need_root
    apply_rules
    install_unit "$SELF"
    log "✅ rules applied and persisted via ${UNIT} (+ ufw's own /etc/ufw/user.rules)."
    log "⚠️  ${UNIT} now executes ${SELF} as root, and that path is writable by"
    log "   ${SUDO_USER:-${USER:-user}} — anyone who can edit it decides what root"
    log "   runs at the next boot. Deploy the root-owned copy instead:"
    log "   sudo ${0} --install-system"
    ;;
  install-system)
    need_root
    install_system_copy
    apply_rules
    install_unit "$SYSTEM_PATH"
    log "✅ rules applied; ${UNIT} executes ${SYSTEM_PATH} (root-owned, not user-writable)."
    log "   After editing ${SELF}, redeploy with: sudo ${0} --install-system"
    ;;
  remove)
    need_root
    if [[ -f "$UNIT_PATH" ]]; then
      systemctl disable --now "$UNIT" 2>/dev/null || true
      rm -f "$UNIT_PATH"
      systemctl daemon-reload
      log "Removed ${UNIT}."
    fi
    if [[ -f "$SYSTEM_PATH" ]]; then
      rm -f "$SYSTEM_PATH"
      log "Removed ${SYSTEM_PATH}."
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
    show_input_allows
    show_unit_state
    ;;
esac
