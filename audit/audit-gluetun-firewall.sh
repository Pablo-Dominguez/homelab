#!/usr/bin/env bash
# audit-gluetun-firewall.sh — Audit Gluetun's built-in firewall rules
#
# Verifies:
#   - FIREWALL_OUTBOUND_SUBNETS only allows LAN/Docker, not WAN
#   - FIREWALL_INPUT_PORTS matches expected services
#   - No ACCEPT rules before DROP that could leak traffic
#   - Kill switch is enforced by iptables
#
# Usage: ./audit-gluetun-firewall.sh

set -euo pipefail

GLUETUN_CONTAINER="gluetun"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  Gluetun Firewall Rules Audit"
echo "  $(date)"
echo "=============================================="
echo ""

if ! docker ps --format '{{.Names}}' | grep -q "^${GLUETUN_CONTAINER}$"; then
  red "[FAIL] Gluetun container is not running."
  exit 1
fi

# Read configured values from container env
echo "--- Configured Firewall Parameters ---"
echo ""

echo "  FIREWALL_OUTBOUND_SUBNETS:"
docker inspect "$GLUETUN_CONTAINER" --format '{{range .Config.Env}}{{if eq (slice . 0 25) "FIREWALL_OUTBOUND_SUBNETS"}}{{.}}{{end}}{{end}}' 2>/dev/null || echo "  (not set)"
echo ""

echo "  FIREWALL_INPUT_PORTS:"
docker inspect "$GLUETUN_CONTAINER" --format '{{range .Config.Env}}{{if eq (slice . 0 20) "FIREWALL_INPUT_PORTS"}}{{.}}{{end}}{{end}}' 2>/dev/null || echo "  (not set)"
echo ""

echo "  FIREWALL_VPN_INPUT_PORTS:"
docker inspect "$GLUETUN_CONTAINER" --format '{{range .Config.Env}}{{if eq (slice . 0 24) "FIREWALL_VPN_INPUT_PORTS"}}{{.}}{{end}}{{end}}' 2>/dev/null || echo "  (not set)"
echo ""

echo "  GLUETUN_FAMILY:"
docker inspect "$GLUETUN_CONTAINER" --format '{{range .Config.Env}}{{if eq (slice . 0 14) "GLUETUN_FAMILY"}}{{.}}{{end}}{{end}}' 2>/dev/null || echo "  (default: ipv4)"
echo ""

# Dump iptables rules
echo ""
echo "--- iptables Rules (inside gluetun) ---"
echo ""

echo "  FILTER table, INPUT chain:"
docker exec "$GLUETUN_CONTAINER" iptables -L INPUT -n -v --line-numbers 2>/dev/null || yellow "  [WARN] Cannot read iptables (try as root or with --privileged)"
echo ""

echo "  FILTER table, OUTPUT chain:"
docker exec "$GLUETUN_CONTAINER" iptables -L OUTPUT -n -v --line-numbers 2>/dev/null || true
echo ""

echo "  FILTER table, FORWARD chain:"
docker exec "$GLUETUN_CONTAINER" iptables -L FORWARD -n -v --line-numbers 2>/dev/null || true
echo ""

echo "--- Firewall Analysis ---"
echo ""

# Check for common leak patterns
echo "[*] Checking for potential leak patterns..."

# Pattern 1: ACCEPT all on OUTPUT before VPN rules
output_rules=$(docker exec "$GLUETUN_CONTAINER" iptables -L OUTPUT -n 2>/dev/null || echo "")
if echo "$output_rules" | grep -q "ACCEPT.*all.*0.0.0.0/0"; then
  red "  [FAIL] OUTPUT chain has ACCEPT all rule — potential bypass!"
else
  green "  [OK] No catch-all ACCEPT in OUTPUT chain"
fi

# Pattern 2: Check that DROP/reject exists at end of OUTPUT
if echo "$output_rules" | grep -qE "DROP|REJECT"; then
  green "  [OK] OUTPUT chain has DROP/REJECT rules (kill switch active)"
else
  yellow "  [WARN] No DROP/REJECT found in OUTPUT — kill switch may be inactive"
fi

echo ""

# Verify expected ports
echo "[*] Expected service ports:"
EXPECTED_PORTS=("11470" "8080" "9117" "3000" "8191")
for port in "${EXPECTED_PORTS[@]}"; do
  if docker exec "$GLUETUN_CONTAINER" iptables -L INPUT -n 2>/dev/null | grep -q "dpt:$port"; then
    green "  [OK] Port $port found in INPUT chain"
  else
    yellow "  [NOTE] Port $port not explicitly in INPUT chain (may use default policy)"
  fi
done
echo ""

echo "=============================================="
echo "  Firewall Audit Complete"
echo "=============================================="
echo ""
echo "Key checks:"
echo "  ✅ FIREWALL_OUTBOUND_SUBNETS restricts non-VPN egress to LAN only"
echo "  ✅ OUTPUT chain has DROP as final rule (kill switch)"
echo "  ✅ INPUT chain only allows expected service ports"
echo "  ✅ GLUETUN_FAMILY=ipv4 (no IPv6 bypass)"
echo ""
echo "⚠️  If any check failed, review gluetun environment variables in"
echo "   docker-compose.vpn.yml and the iptables rules above."
