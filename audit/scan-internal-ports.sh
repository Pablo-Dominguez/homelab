#!/usr/bin/env bash
# scan-internal-ports.sh — Scan all published ports on the homelab host
#
# Verifies which ports are listening and whether they respond as expected.
#
# Usage: ./scan-internal-ports.sh

set -euo pipefail

# Host address to probe: HOST_IP from the environment wins, otherwise
# HOMELAB_HOST_IP from .env (read through scripts/lib/compose.sh, which is safe when the
# repository is locked: a ciphertext .env yields the placeholder instead of a
# garbage hostname), otherwise the documented placeholder.
# shellcheck source=../scripts/lib/compose.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../scripts/lib/compose.sh"
HOST_IP="${HOST_IP:-$(homelab_env_address HOMELAB_HOST_IP 192.168.1.100)}"

# nc is how the CLOSED_PORTS section proves a port is not published; without it
# every "closed" answer would be a guess, so refuse to run.
for dep in nc curl; do
  if ! command -v "$dep" >/dev/null 2>&1; then
    echo "ERROR: '$dep' is required (apt install netcat-openbsd curl)" >&2
    exit 1
  fi
done

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  Internal Port Scan"
echo "  Host: $HOST_IP"
echo "  $(date)"
echo "=============================================="
echo ""

# Port definition: port/protocol,service,expected_exposure,expected_response
# Admin UIs (AdGuard, Portainer, Komga, wg-easy) are no longer host-published:
# they are Traefik routers on subdomains of ${DOMAIN}, so they appear in
# CLOSED_PORTS below instead of here.
PORTS=(
  "80/tcp|Traefik HTTP|Public|301/302 (redirect to HTTPS)"
  "443/tcp|Traefik HTTPS|Public|200/401 (TLS-terminated)"
  "53/tcp|AdGuard DNS|LAN|responds (DNS)"
  "53/udp|AdGuard DNS|LAN|responds (DNS)"
  "3005/tcp|Homepage|LAN|200"
  "51820/udp|WireGuard VPN|Public|responds (WireGuard handshake)"
  "9090/tcp|Doku|LAN|200"
  "9117/tcp|Jackett (via gluetun)|LAN|200/302"
  "11470/tcp|Stremio (via gluetun)|LAN|200"
)

# Ports that must NOT be published any more (SECURITY.md N3/N4/N6). Every one of
# them used to bypass Traefik's allowlist + auth chain.
CLOSED_PORTS=(
  "3001/tcp|AdGuard Setup Wizard|re-add 3001:3000/tcp only while re-running the wizard"
  "3002/tcp|AdGuard Dashboard|routed at https://adguard.<DOMAIN>"
  "8080/tcp|Stremio Addon|unpublished; Comet reaches it inside the VPN namespace"
  "8081/tcp|Komga|routed at https://komga.<DOMAIN>"
  "9000/tcp|Portainer|routed at https://portainer.<DOMAIN>"
  "51821/tcp|WireGuard Admin|routed at https://wg.<DOMAIN>"
)

PASS=0
WARN=0
FAIL=0

for entry in "${PORTS[@]}"; do
  IFS='|' read -r port_spec service expected_exposure expected_response <<< "$entry"
  port="${port_spec%/*}"
  proto="${port_spec#*/}"

  echo "--- $service ($port/$proto) ---"
  echo "  Expected: $expected_exposure — $expected_response"

  if [[ "$proto" == "udp" ]]; then
    # UDP check via nc
    if nc -z -u -w 2 "$HOST_IP" "$port" 2>/dev/null; then
      if [[ "$expected_exposure" == "LAN" ]]; then
        green "  ✅ Responding (LAN)"
        PASS=$((PASS + 1))
      else
        green "  ✅ Responding (Public — intended)"
        PASS=$((PASS + 1))
      fi
    else
      yellow "  ⚠️  No response (service may be down)"
      WARN=$((WARN + 1))
    fi
  else
    # 53/tcp speaks DNS, not HTTP — probe it with nc instead of curl.
    if [[ "$port" == "53" ]]; then
      if nc -z -w 3 "$HOST_IP" "$port" 2>/dev/null; then
        green "  ✅ Responding (TCP) — LAN-only as expected"
        PASS=$((PASS + 1))
      else
        yellow "  ⚠️  No response (service may be down)"
        WARN=$((WARN + 1))
      fi
      echo ""
      continue
    fi

    # TCP check via curl. Note: curl prints "000" (and exits non-zero) when the
    # connection fails, so capture the code first and only then fall back to ERR
    # — `curl ... || echo ERR` would concatenate them into "000ERR" and the
    # case below would treat a closed port as responding.
    http_code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 \
      "http://${HOST_IP}:${port}" 2>/dev/null) || http_code="ERR"

    case "$http_code" in
      ERR|000)
        yellow "  ⚠️  No response — service may be down"
        WARN=$((WARN + 1))
        ;;
      *)
        if [[ "$expected_exposure" == "Public" ]]; then
          yellow "  ⚠️  Port $port responded from LAN check (expected, but verify WAN ACL)"
          WARN=$((WARN + 1))
        else
          green "  ✅ Responding ($http_code) — LAN-only as expected"
          PASS=$((PASS + 1))
        fi
        ;;
    esac
  fi
  echo ""
done

echo ""
# Unpublished host ports must stay closed. Probe with nc (protocol-agnostic):
# `curl ... || echo ERR` used to concatenate "000" and "ERR" into "000ERR", so
# a closed port was reported as responding.
for entry in "${CLOSED_PORTS[@]}"; do
  IFS='|' read -r port_spec service note <<< "$entry"
  port="${port_spec%/*}"
  echo "--- $service ($port_spec) ---"
  echo "  Expected: CLOSED — $note"
  if nc -z -w 3 "$HOST_IP" "$port" 2>/dev/null; then
    red "  ❌ Port $port answered — it must not be published on the host"
    FAIL=$((FAIL + 1))
  else
    green "  ✅ Port $port is closed"
    PASS=$((PASS + 1))
  fi
  echo ""
done

echo "=============================================="
echo "  Internal Port Scan — Summary"
echo "=============================================="
echo "  Pass:  $PASS"
echo "  Warn:  $WARN"
echo "  Fail:  $FAIL"
echo ""

# Flag unexpected exposures
echo "⚠️  Ports that should be reviewed:"
echo "  - 9117, 11470 (gluetun) — verify firewalled to LAN (firewall-docker-user.sh)"
echo "  - 3005 (homepage), 9090 (doku) — published LAN-only ports with no Traefik in front"
echo "  - admin UIs publish no port any more: https://adguard|portainer|komga|wg.<DOMAIN>"
echo ""
echo "Run ./scan-external-ports.sh from OUTSIDE your LAN to verify"
echo "that LAN-only ports are not reachable from the internet."
