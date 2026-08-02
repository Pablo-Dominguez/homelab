#!/usr/bin/env bash
# verify-vpn-ip.sh — Verify the VPN egress IP is from Windscribe, not the ISP
#
# Quick check that gluetun's outbound traffic exits through the VPN tunnel
# and the visible IP is the VPN provider's, not the home ISP.
#
# Usage:
#   ./verify-vpn-ip.sh                    # One-time check
#   ./verify-vpn-ip.sh --watch            # Monitor every 60s

set -euo pipefail

GLUETUN_CONTAINER="gluetun"
WATCH_MODE=false

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

[[ "${1:-}" == "--watch" ]] && WATCH_MODE=true

echo "=============================================="
echo "  VPN IP Verification"
echo "  $(date)"
echo "=============================================="
echo ""

if ! docker ps --format '{{.Names}}' | grep -q "^${GLUETUN_CONTAINER}$"; then
  red "[FAIL] Gluetun container is not running."
  exit 1
fi

check_ip() {
  local timestamp="$1"

  # Get egress IP from inside gluetun
  VPN_IP=$(docker exec "$GLUETUN_CONTAINER" curl -s --connect-timeout 10 "http://ifconfig.co" 2>/dev/null || echo "UNREACHABLE")

  # Get host's actual IP (for comparison)
  HOST_IP=$(curl -s --connect-timeout 5 "http://ifconfig.co" 2>/dev/null || echo "UNREACHABLE")

  echo "[$timestamp]"
  echo "  VPN egress IP (gluetun): $VPN_IP"
  echo "  Host direct IP:          $HOST_IP"

  if [[ "$VPN_IP" == "UNREACHABLE" ]]; then
    yellow "  ⚠️  VPN tunnel may be DOWN — gluetun cannot reach internet"
  elif [[ "$VPN_IP" == "$HOST_IP" ]]; then
    red "  ❌ LEAK DETECTED: VPN IP matches host IP — traffic is NOT going through VPN!"
  else
    green "  ✅ VPN is active — egress IP differs from host IP"
  fi
  echo ""
}

if $WATCH_MODE; then
  echo "Watching VPN IP (Ctrl+C to stop)..."
  echo ""
  while true; do
    check_ip "$(date +%H:%M:%S)"
    sleep 60
  done
else
  check_ip "$(date +%H:%M:%S)"

  # Also verify from one of the VPN-bound containers
  echo "[*] Cross-check from jackett container..."
  if docker ps --format '{{.Names}}' | grep -q "^jackett$"; then
    JACKETT_IP=$(docker exec jackett curl -s --connect-timeout 10 "http://ifconfig.co" 2>/dev/null || echo "UNREACHABLE")
    echo "  Jackett egress IP: $JACKETT_IP"
    if [[ "$JACKETT_IP" == "$VPN_IP" ]]; then
      green "  ✅ Jackett uses same VPN IP"
    else
      yellow "  ⚠️  Jackett IP differs from gluetun IP — check network mode"
    fi
  fi
  echo ""
fi

echo "Use --watch for continuous monitoring (checks every 60s)."
