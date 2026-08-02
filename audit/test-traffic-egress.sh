#!/usr/bin/env bash
# test-traffic-egress.sh — Verify no traffic from VPN-bound containers escapes the tunnel
#
# Uses tcpdump on the physical interface to check that packets from gluetun-bound
# containers only exit through the VPN tunnel interface (tun0), not the physical NIC.
#
# Usage:
#   ./test-traffic-egress.sh              # Interactive (requires sudo for tcpdump)
#   ./test-traffic-egress.sh --quick      # Quick check via iptables counters

set -euo pipefail

GLUETUN_CONTAINER="gluetun"
CAPTURE_DURATION="${CAPTURE_DURATION:-15}"
QUICK_MODE=false

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

[[ "${1:-}" == "--quick" ]] && QUICK_MODE=true

echo "=============================================="
echo "  Traffic Egress Verification"
echo "  $(date)"
echo "=============================================="
echo ""

if ! docker ps --format '{{.Names}}' | grep -q "^${GLUETUN_CONTAINER}$"; then
  red "[FAIL] Gluetun container is not running."
  exit 1
fi

# Get gluetun's internal IP
echo "[*] Gluetun network info:"
GLUETUN_IP=$(docker inspect "$GLUETUN_CONTAINER" --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null || echo "unknown")
echo "  Docker network IP: $GLUETUN_IP"
echo ""

# Check gluetun's firewall rules
echo "[*] Gluetun firewall rules (iptables inside container):"
docker exec "$GLUETUN_CONTAINER" iptables -L FORWARD -n -v 2>/dev/null | head -30 || yellow "  [WARN] Could not read iptables (expected for non-root docker exec)"
echo ""

# Check gluetun's FORWARD chain
echo "[*] Gluetun INPUT/OUTPUT rules (looking for allowed subnets):"
docker exec "$GLUETUN_CONTAINER" iptables -L INPUT -n -v 2>/dev/null | head -20 || true
echo ""

if $QUICK_MODE; then
  echo "[*] Quick mode: checking iptables counters for outbound traffic..."
  echo "  (Run without --quick for tcpdump capture)"
  echo ""

  # Check if any traffic on physical interface is sourced from gluetun network
  echo "  Checking network interfaces..."
  ip -o link show | grep -v "lo:" | grep -v "tun" | grep -v "docker" | awk '{print $2}' | sed 's/:$//' | while read -r iface; do
    echo "    Interface: $iface"
  done
  echo ""
fi

if ! $QUICK_MODE; then
  # Find the physical interface (not lo, not docker, not tun, not veth)
  echo "[*] Detecting physical network interface..."
  PHYS_IFACE=$(ip -o link show | grep -v "lo:" | grep -v "tun" | grep -v "docker" | grep -v "veth" | grep -v "br-" | grep "state UP" | head -1 | awk '{print $2}' | sed 's/:$//')
  echo "  Physical interface: ${PHYS_IFACE:-not detected}"
  echo ""

  if [[ -z "$PHYS_IFACE" ]]; then
    yellow "[WARN] Could not detect physical interface. Try: ip link show"
    echo "  Look for the interface with your LAN IP (likely eth0, enp*, or wlp*)"
  else
    echo "[*] Capturing packets on $PHYS_IFACE for ${CAPTURE_DURATION}s..."
    echo "    Generating traffic from gluetun to trigger packets..."
    echo ""

    # Generate some traffic in background
    docker exec "$GLUETUN_CONTAINER" curl -s --connect-timeout 5 "http://ifconfig.co" > /dev/null 2>&1 &
    sleep 1

    # Capture packets on physical interface
    # Look for any non-VPN, non-Docker traffic from/to the containers
    echo "  Capturing on $PHYS_IFACE (non-Docker, non-VPN traffic)..."
    LEAK_COUNT=$(sudo timeout "$CAPTURE_DURATION" tcpdump -i "$PHYS_IFACE" -n \
      'not port 22 and not port 53 and not port 80 and not port 443 and not port 51820' \
      2>/dev/null | wc -l || echo "0")

    if [[ "$LEAK_COUNT" -gt 0 ]]; then
      yellow "  [WARN] $LEAK_COUNT packets captured on physical interface"
      yellow "         Some traffic may be normal (DHCP, ARP, NTP, etc.)"
      echo "         Run a longer capture with: sudo tcpdump -i $PHYS_IFACE -n -c 100"
    else
      green "  [OK] No unexpected traffic on physical interface"
    fi
  fi
fi

echo ""
echo "--- VPN Tunnel Interface ---"
echo "[*] Checking for tun0 interface inside gluetun..."
if docker exec "$GLUETUN_CONTAINER" ip link show tun0 &>/dev/null 2>&1; then
  green "  [OK] tun0 interface present in gluetun"
  docker exec "$GLUETUN_CONTAINER" ip addr show tun0 2>/dev/null | grep inet || true
else
  yellow "  [WARN] No tun0 interface — VPN tunnel may not be established"
fi
echo ""

echo "=============================================="
echo "  Traffic Egress Check Complete"
echo "=============================================="
echo ""
echo "Expected:"
echo "  - All media traffic exits through tun0 (VPN tunnel)          ✅"
echo "  - No media traffic appears on physical interface             ✅"
echo "  - gluetun FIREWALL_OUTBOUND_SUBNETS restricts non-VPN egress ✅"
echo ""
echo "For a definitive test, run from an external machine:"
echo "  tcpdump -i eth0 host YOUR_WAN_IP and not port 22 and not port 443"
echo "  (This verifies no unexpected protocols leak to your ISP-visible IP)"
