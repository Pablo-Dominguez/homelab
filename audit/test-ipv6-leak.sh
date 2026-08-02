#!/usr/bin/env bash
# test-ipv6-leak.sh — Verify IPv6 traffic does not bypass the VPN tunnel
#
# Gluetun is configured with FIREWALL_VPN_INPUT_PORTS but IPv6 can leak
# around iptables rules if the host has IPv6 connectivity.
#
# Usage: ./test-ipv6-leak.sh

set -euo pipefail

GLUETUN_CONTAINER="gluetun"
VPN_SERVICES=("stremio-server" "jackett")

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  IPv6 Leak Test"
echo "  $(date)"
echo "=============================================="
echo ""

if ! docker ps --format '{{.Names}}' | grep -q "^${GLUETUN_CONTAINER}$"; then
  red "[FAIL] Gluetun container is not running."
  exit 1
fi

# Check if gluetun has IPv6
echo "[*] Checking IPv6 status in gluetun..."
echo ""

# Check gluetun IPv6 configuration
echo "  GLUETUN_FAMILY env:"
docker inspect "$GLUETUN_CONTAINER" --format '{{range .Config.Env}}{{if eq (slice . 0 14) "GLUETUN_FAMILY"}}{{.}}{{end}}{{end}}' 2>/dev/null || echo "  (not set — defaults to ipv4)"
echo ""

# Check for IPv6 addresses inside gluetun
echo "  IPv6 addresses in gluetun:"
docker exec "$GLUETUN_CONTAINER" ip -6 addr show 2>/dev/null || echo "  (no IPv6 or ip command not available)"
echo ""

# Check for IPv6 default route
echo "  IPv6 routes in gluetun:"
docker exec "$GLUETUN_CONTAINER" ip -6 route show 2>/dev/null || echo "  (no IPv6 routes)"
echo ""

# Try to reach an IPv6 endpoint
echo "[*] Testing IPv6 connectivity from gluetun..."
if docker exec "$GLUETUN_CONTAINER" curl -6 -s --connect-timeout 5 "http://ifconfig.co" > /dev/null 2>&1; then
  v6_ip=$(docker exec "$GLUETUN_CONTAINER" curl -6 -s --connect-timeout 5 "http://ifconfig.co" 2>/dev/null || echo "unknown")
  red "[FAIL] IPv6 IS ACTIVE in gluetun — egress IP: $v6_ip"
  echo "         This IPv6 address may be your REAL ISP IPv6, not VPN!"
else
  green "[OK] IPv6 connectivity blocked in gluetun — no IPv6 leak"
fi
echo ""

# Check containers sharing gluetun's network
echo "[*] Checking IPv6 in VPN-bound containers..."
for svc in "${VPN_SERVICES[@]}"; do
  if docker ps --format '{{.Names}}' | grep -q "^${svc}$"; then
    if docker exec "$svc" ping6 -c 1 -W 2 google.com &>/dev/null 2>&1; then
      red "  [FAIL] $svc: IPv6 is reachable — potential leak!"
    else
      green "  [OK] $svc: IPv6 not reachable"
    fi
  else
    yellow "  [SKIP] $svc: not running"
  fi
done
echo ""

# Check host-level IPv6
echo "[*] Host IPv6 status:"
if ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
  yellow "  [WARN] Host has global IPv6 addresses:"
  ip -6 addr show scope global 2>/dev/null | grep inet6 | while read -r line; do
    echo "    $line"
  done
  echo ""
  echo "  ⚠️  If the host has IPv6 and gluetun doesn't filter it,"
  echo "     containers might use IPv6 egress bypassing the VPN."
  echo ""
  echo "  Mitigation options:"
  echo "  1. Disable IPv6 on the host: sysctl -w net.ipv6.conf.all.disable_ipv6=1"
  echo "  2. Block IPv6 forwarding in Docker: {\"ipv6\": false} in daemon.json"
  echo "  3. Add IPv6 DROP rules in gluetun's firewall"
else
  green "  [OK] Host has no global IPv6 — no IPv6 leak possible"
fi
echo ""

echo "=============================================="
echo "  IPv6 Leak Test Complete"
echo "=============================================="
