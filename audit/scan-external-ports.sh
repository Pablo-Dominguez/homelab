#!/usr/bin/env bash
# scan-external-ports.sh — Check WAN exposure of homelab ports
#
# This script CANNOT be run from within the LAN. It provides instructions
# and helper commands for external verification.
#
# Usage: ./scan-external-ports.sh [WAN_IP]

set -euo pipefail

WAN_IP="${1:-}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  External (WAN) Port Scan"
echo "  $(date)"
echo "=============================================="
echo ""

# Try to detect WAN IP
if [ -z "$WAN_IP" ]; then
  WAN_IP=$(curl -s --connect-timeout 5 http://ifconfig.co 2>/dev/null || echo "")
  if [ -n "$WAN_IP" ]; then
    echo "Detected WAN IP: $WAN_IP"
  else
    echo "Could not auto-detect WAN IP."
  fi
fi

if [ -z "$WAN_IP" ]; then
  echo "Usage: $0 <YOUR_WAN_IP>"
  echo "Find your WAN IP: curl -s ifconfig.co"
  exit 1
fi

echo ""
echo "⚠️  WARNING: Port scanning from within your LAN to your WAN IP"
echo "   may produce misleading results (hairpin NAT)."
echo ""
echo "   For accurate results, run these commands from a machine"
echo "   OUTSIDE your LAN (VPS, mobile hotspot, cloud shell, etc.)."
echo ""

# Ports that SHOULD be reachable from WAN
EXPECTED_OPEN=(
  "80/tcp|Traefik HTTP (redirect to HTTPS)"
  "443/tcp|Traefik HTTPS"
  "51820/udp|WireGuard VPN"
)

# Ports that should NOT be reachable from WAN
EXPECTED_CLOSED=(
  "53/tcp|AdGuard DNS"
  "3001/tcp|AdGuard Setup Wizard"
  "3002/tcp|AdGuard Dashboard"
  "3005/tcp|Homepage"
  "51821/tcp|WireGuard Admin"
  "8081/tcp|Komga"
  "9000/tcp|Portainer"
  "9090/tcp|Doku"
  "9117/tcp|Jackett"
  "11470/tcp|Stremio Server"
  "8080/tcp|Stremio Addon"
)

echo "--- Commands to run from an EXTERNAL machine ---"
echo ""
echo "# Copy-paste this block to an external machine:"
echo ""

echo "WAN_IP=$WAN_IP"
echo ""

echo "# Ports that SHOULD be reachable:"
for entry in "${EXPECTED_OPEN[@]}"; do
  IFS='|' read -r port_spec desc <<< "$entry"
  port="${port_spec%/*}"
  proto="${port_spec#*/}"
  if [[ "$proto" == "udp" ]]; then
    echo "echo -n '$desc ($port_spec): '; nc -z -u -w 3 \$WAN_IP $port && echo 'REACHABLE ✅' || echo 'BLOCKED ❌'"
  else
    echo "echo -n '$desc ($port_spec): '; curl -s --connect-timeout 3 http://\$WAN_IP:$port > /dev/null 2>&1 && echo 'REACHABLE ✅' || echo 'BLOCKED ❌'"
  fi
done
echo ""

echo "# Ports that should NOT be reachable:"
for entry in "${EXPECTED_CLOSED[@]}"; do
  IFS='|' read -r port_spec desc <<< "$entry"
  port="${port_spec%/*}"
  echo "echo -n '$desc ($port_spec): '; curl -s --connect-timeout 3 http://\$WAN_IP:$port > /dev/null 2>&1 && echo 'EXPOSED ❌' || echo 'BLOCKED ✅'"
done
echo ""

echo "--- Expected Results ---"
echo ""
echo "| Port       | Service            | WAN Status |"
echo "|------------|--------------------|------------|"
echo "| 80/tcp     | Traefik HTTP       | ✅ Open    |"
echo "| 443/tcp    | Traefik HTTPS      | ✅ Open    |"
echo "| 51820/udp  | WireGuard VPN      | ✅ Open    |"
echo "| 53/tcp     | AdGuard DNS        | ❌ Blocked |"
echo "| 3001/tcp   | AdGuard Setup      | ❌ Blocked |"
echo "| 3002/tcp   | AdGuard Dashboard  | ❌ Blocked |"
echo "| 3005/tcp   | Homepage           | ❌ Blocked |"
echo "| 51821/tcp  | WireGuard Admin    | ❌ Blocked |"
echo "| 8081/tcp   | Komga              | ❌ Blocked |"
echo "| 9000/tcp   | Portainer          | ❌ Blocked |"
echo "| 9090/tcp   | Doku               | ❌ Blocked |"
echo "| 9117/tcp   | Jackett            | ❌ Blocked |"
echo "| 11470/tcp  | Stremio Server     | ❌ Blocked |"
echo "| 8080/tcp   | Stremio Addon      | ❌ Blocked |"
echo ""
echo "If any LAN-only port is reachable from WAN, add firewall rules immediately."
