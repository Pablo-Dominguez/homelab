#!/usr/bin/env bash
# scan-internal-ports.sh — Scan all published ports on the homelab host
#
# Verifies which ports are listening and whether they respond as expected.
#
# Usage: ./scan-internal-ports.sh

set -euo pipefail

HOST_IP="${HOST_IP:-192.168.1.100}"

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
PORTS=(
  "80/tcp|Traefik HTTP|Public|301/302 (redirect to HTTPS)"
  "443/tcp|Traefik HTTPS|Public|200/401 (TLS-terminated)"
  "53/tcp|AdGuard DNS|LAN|responds (DNS)"
  "53/udp|AdGuard DNS|LAN|responds (DNS)"
  "3001/tcp|AdGuard Setup Wizard|LAN|200 (should be disabled)"
  "3002/tcp|AdGuard Dashboard|LAN|200"
  "3005/tcp|Homepage|LAN|200"
  "51820/udp|WireGuard VPN|Public|responds (WireGuard handshake)"
  "51821/tcp|WireGuard Admin|LAN|200"
  "8081/tcp|Komga|LAN|200/302"
  "9000/tcp|Portainer|LAN|200"
  "9090/tcp|Doku|LAN|200"
  "9117/tcp|Jackett (via gluetun)|LAN|200/302"
  "11470/tcp|Stremio (via gluetun)|LAN|200"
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
# 8080 (the Stremio addon) is intentionally unpublished — Comet reaches it
# inside the VPN namespace. It must not answer on the host.
echo "--- Stremio Addon (8080/tcp) ---"
echo "  Expected: CLOSED — addon is not published on the host"
if curl -s -o /dev/null --connect-timeout 3 "http://${HOST_IP}:8080" 2>/dev/null; then
  red "  ❌ Port 8080 responded — the addon port should be unpublished"
  FAIL=$((FAIL + 1))
else
  green "  ✅ Port 8080 is closed"
  PASS=$((PASS + 1))
fi
echo ""

echo "=============================================="
echo "  Internal Port Scan — Summary"
echo "=============================================="
echo "  Pass:  $PASS"
echo "  Warn:  $WARN"
echo "  Fail:  $FAIL"
echo ""

# Flag unexpected exposures
echo "⚠️  Ports that should be reviewed:"
echo "  - 3001 (AdGuard setup wizard) — remove if setup complete"
echo "  - 51821 (WireGuard admin) — consider removing post-setup"
echo "  - 9117, 11470 (gluetun) — verify firewalled to LAN"
echo "  - 9000 (Portainer) — verify firewalled to LAN"
echo ""
echo "Run ./scan-external-ports.sh from OUTSIDE your LAN to verify"
echo "that LAN-only ports are not reachable from the internet."
