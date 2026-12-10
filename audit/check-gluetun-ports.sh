#!/usr/bin/env bash
# check-gluetun-ports.sh — Verify gluetun-published ports are firewalled to LAN-only
#
# Gluetun publishes ports 11470 (Stremio) and 9117 (Jackett) directly on the
# host — these bypass Traefik's auth chain entirely. 8080 (the Stremio addon)
# used to be published too and is now intentionally closed; it is reached from
# inside the VPN namespace (comet -> http://gluetun:9117), never from the host.
# This script verifies those ports are not reachable from WAN.
#
# Usage:
#   ./check-gluetun-ports.sh              # Check from LAN (on the host)
#   ./check-gluetun-ports.sh --external   # Instructions for external check

set -euo pipefail

# Host address to probe: HOST_IP from the environment wins, otherwise
# HOMELAB_HOST_IP from .env (read through scripts/lib/compose.sh, which is safe when the
# repository is locked), otherwise the documented placeholder.
# shellcheck source=../scripts/lib/compose.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../scripts/lib/compose.sh"
HOST_IP="${HOST_IP:-$(homelab_env_address HOMELAB_HOST_IP 192.168.1.100)}"
GLUETUN_PORTS=(11470 9117)

echo "=== Gluetun Port Exposure Audit — $(date +%Y-%m-%d) ==="
echo ""

if [[ "${1:-}" == "--external" ]]; then
  echo "This check must be run from a machine OUTSIDE your LAN."
  echo ""
  echo "Run the following from an external machine (VPS, mobile hotspot, etc.):"
  echo ""
  for port in "${GLUETUN_PORTS[@]}"; do
    echo "  curl -s --connect-timeout 5 http://YOUR_WAN_IP:$port && echo 'REACHABLE ⚠️' || echo 'BLOCKED ✅'"
  done
  echo ""
  echo "To find your WAN IP: curl -s ifconfig.co"
  echo ""
  echo "Expected result: ALL ports should be BLOCKED from WAN."
  echo "If any port responds, it's exposed to the internet bypassing Traefik auth."
  exit 0
fi

# Check iptables rules for these ports
echo "[*] Checking iptables rules for gluetun ports..."

if command -v iptables &>/dev/null; then
  for port in "${GLUETUN_PORTS[@]}"; do
    echo ""
    echo "  Port $port:"
    rules=$(sudo iptables -L INPUT -n --line-numbers 2>/dev/null | grep -E "dpt:${port}\b" || echo "    No iptables INPUT rules found for port $port")
    echo "    $rules"
  done
else
  echo "  iptables not available — checking via local curl..."
fi

echo ""

# Check from localhost (these should be reachable from LAN)
echo "[*] Verifying ports are reachable from LAN (host):"
for port in "${GLUETUN_PORTS[@]}"; do
  if curl -s --connect-timeout 3 "http://${HOST_IP}:${port}" > /dev/null 2>&1; then
    echo "  ✅ Port $port — reachable from LAN (expected)"
  else
    echo "  ❌ Port $port — NOT reachable from LAN (unexpected — is gluetun running?)"
  fi
done

echo ""

# Check UFW status
echo "[*] UFW status:"
if command -v ufw &>/dev/null; then
  sudo ufw status verbose 2>/dev/null | head -20 || echo "  UFW not active or not installed"
else
  echo "  UFW not installed"
fi

echo ""
echo "=== Risk Assessment ==="
echo "⚠️  HIGH: Ports 11470, 9117 are published on the host via gluetun"
echo "    → These services bypass Traefik's auth chain entirely"
echo "    → Anyone on the LAN (or WAN if firewall misconfigured) can reach them"
echo ""
echo "=== Recommendations ==="
echo "1. Add iptables rules to restrict these ports to LAN only:"
echo "   iptables -A INPUT -i <wan_iface> -p tcp -m multiport --dports 11470,9117 -j DROP"
echo "2. Or remove the port mappings from docker-compose.vpn.yml if not needed:"
echo "   - Remove '11470:11470', '9117:9117' from gluetun ports"
echo "3. Access Stremio/Jackett via Traefik (through auth) instead of direct ports"
