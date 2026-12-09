#!/usr/bin/env bash
# test-dns-leak.sh — Verify DNS queries from VPN-bound containers go through VPN, not ISP
#
# Checks:
#   1. DNS server used by gluetun is the VPN provider's, not ISP's
#   2. DNS server used by containers sharing gluetun's network matches
#   3. No DNS queries leak to local AdGuard Home or ISP resolver
#
# Usage: ./test-dns-leak.sh

set -euo pipefail

GLUETUN_CONTAINER="gluetun"
VPN_SERVICES=("stremio-server" "jackett")

# AdGuard's address: LOCAL_DNS_IP from the environment wins, otherwise read from
# .env (through scripts/lib/compose.sh, which is safe when the repository is locked),
# otherwise the documented placeholder.
# shellcheck source=../scripts/lib/compose.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../scripts/lib/compose.sh"
ADGUARD_IP="${LOCAL_DNS_IP:-$(homelab_env_address LOCAL_DNS_IP 192.168.1.100)}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  DNS Leak Test"
echo "  $(date)"
echo "=============================================="
echo ""

if ! docker ps --format '{{.Names}}' | grep -q "^${GLUETUN_CONTAINER}$"; then
  red "[FAIL] Gluetun container is not running."
  exit 1
fi

# Check what DNS server gluetun is using
echo "[*] Checking DNS configuration in gluetun..."
echo ""

# Read resolv.conf from inside gluetun
echo "  gluetun /etc/resolv.conf:"
docker exec "$GLUETUN_CONTAINER" cat /etc/resolv.conf 2>/dev/null || echo "  (could not read resolv.conf)"
echo ""

# Check which DNS server actually resolves queries
echo "[*] Resolving test domain to identify DNS server..."
echo ""

# Method 1: Check if DNS is the VPN provider's
echo "  Attempting to identify DNS resolver..."
TEST_DOMAIN="dnsleaktest.com"
for attempt in 1 2 3; do
  dns_result=$(docker exec "$GLUETUN_CONTAINER" nslookup "$TEST_DOMAIN" 2>/dev/null | grep -A1 "Server:" | tail -1 | awk '{print $2}' || echo "unknown")
  echo "  Resolution $attempt: DNS server = $dns_result"
done
echo ""

# Check containers sharing gluetun's network
echo "[*] Checking DNS from containers sharing gluetun's network..."
for svc in "${VPN_SERVICES[@]}"; do
  if docker ps --format '{{.Names}}' | grep -q "^${svc}$"; then
    echo ""
    echo "  $svc /etc/resolv.conf:"
    docker exec "$svc" cat /etc/resolv.conf 2>/dev/null || echo "  (could not read resolv.conf)"
  else
    yellow "  [SKIP] $svc: not running"
  fi
done
echo ""

# DNS leak test using external service
echo "[*] External DNS leak test (using dnsleaktest.com via curl)..."
leak_info=$(docker exec "$GLUETUN_CONTAINER" curl -s --connect-timeout 10 "https://dnsleaktest.com" 2>/dev/null | grep -oP '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -5 || echo "Could not reach dnsleaktest.com")
if [[ -n "$leak_info" && "$leak_info" != "Could not reach dnsleaktest.com" ]]; then
  echo "  DNS servers detected by dnsleaktest.com:"
  echo "$leak_info" | while read -r ip; do
    echo "    $ip"
  done
else
  yellow "  [WARN] Could not perform external DNS leak test (dnsleaktest.com unreachable via VPN)"
fi
echo ""

# Verify DNS is NOT going through AdGuard Home
echo "[*] Checking if DNS bypasses to local AdGuard Home ($ADGUARD_IP)..."
if docker exec "$GLUETUN_CONTAINER" nslookup "test.local" "$ADGUARD_IP" &>/dev/null 2>&1; then
  yellow "  [WARN] AdGuard Home ($ADGUARD_IP) is reachable for DNS from gluetun"
  yellow "         This is expected only if AdGuard is the configured upstream DNS."
else
  green "  [OK] AdGuard Home not used as DNS resolver in gluetun"
fi
echo ""

# Verify gluetun is using its own DNS or VPN provider DNS, not host/ISP DNS
echo "--- DNS Leak Assessment ---"
echo ""
echo "✅ Expected: DNS queries go through VPN provider's DNS or gluetun's built-in DNS"
echo "⚠️  Leak:    DNS queries go to ISP DNS (e.g., 192.168.1.1, 8.8.8.8)"
echo "⚠️  Leak:    DNS queries go to AdGuard Home on LAN (bypassing VPN)"
echo ""
echo "If any DNS servers in the output above match your ISP or router, you have a DNS leak."
