#!/usr/bin/env bash
# test-vpn-killswitch.sh — Verify Gluetun's VPN kill switch works
#
# Tests that when the VPN tunnel drops, containers using network_mode: "service:gluetun"
# lose ALL internet connectivity (no fallback to host network, no leak).
#
# Services sharing gluetun's network: stremio-server, jackett, flaresolverr, comet
#
# Usage: ./test-vpn-killswitch.sh

set -euo pipefail

GLUETUN_CONTAINER="gluetun"
VPN_SERVICES=("stremio-server" "jackett" "flaresolverr" "comet")
TEST_ENDPOINT="${TEST_ENDPOINT:-http://ifconfig.co}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  VPN Kill Switch Test"
echo "  $(date)"
echo "=============================================="
echo ""

# Check gluetun is running
if ! docker ps --format '{{.Names}}' | grep -q "^${GLUETUN_CONTAINER}$"; then
  red "[FAIL] Gluetun container is not running. Start the stack first."
  exit 1
fi

# --- Phase 1: Baseline (VPN is up) ---
echo "--- Phase 1: Baseline (VPN should be up) ---"
echo ""

echo "[*] Checking VPN IP from gluetun..."
VPN_IP=$(docker exec "$GLUETUN_CONTAINER" curl -s --connect-timeout 10 "$TEST_ENDPOINT" 2>/dev/null || echo "UNREACHABLE")
if [[ "$VPN_IP" == "UNREACHABLE" ]]; then
  yellow "[WARN] Cannot reach $TEST_ENDPOINT from gluetun — VPN may be down already"
else
  green "[OK] Gluetun egress IP: $VPN_IP"
fi
echo ""

echo "[*] Checking connectivity from VPN-bound services..."
for svc in "${VPN_SERVICES[@]}"; do
  if docker ps --format '{{.Names}}' | grep -q "^${svc}$"; then
    svc_ip=$(docker exec "$svc" curl -s --connect-timeout 5 "$TEST_ENDPOINT" 2>/dev/null || echo "UNREACHABLE")
    if [[ "$svc_ip" == "UNREACHABLE" ]]; then
      yellow "[WARN] $svc: cannot reach internet (unexpected with VPN up)"
    elif [[ "$svc_ip" == "$VPN_IP" ]]; then
      green "[OK] $svc: $svc_ip (matches VPN IP)"
    else
      red "[FAIL] $svc: $svc_ip (DIFFERS from VPN IP $VPN_IP — possible leak!)"
    fi
  else
    yellow "[SKIP] $svc: container not running"
  fi
done
echo ""

# --- Phase 2: Simulate VPN drop ---
echo "--- Phase 2: VPN Drop Simulation ---"
echo ""
echo "[*] Pausing gluetun container to simulate VPN failure..."
docker pause "$GLUETUN_CONTAINER"
sleep 3

echo "[*] Testing connectivity during VPN pause..."
for svc in "${VPN_SERVICES[@]}"; do
  if docker ps --format '{{.Names}}' | grep -q "^${svc}$"; then
    # When gluetun is paused, containers sharing its network stack
    # should lose all connectivity
    if docker exec "$svc" curl -s --connect-timeout 3 "$TEST_ENDPOINT" > /dev/null 2>&1; then
      red "[FAIL] $svc: STILL HAS INTERNET during VPN pause — KILL SWITCH FAILED!"
    else
      green "[OK] $svc: no connectivity (kill switch working)"
    fi
  fi
done
echo ""

# --- Phase 3: Restore VPN ---
echo "--- Phase 3: Restore VPN ---"
echo ""
echo "[*] Unpausing gluetun..."
docker unpause "$GLUETUN_CONTAINER"
echo "[*] Waiting for VPN to re-establish (15s)..."
sleep 15

echo "[*] Verifying connectivity restored..."
for svc in "${VPN_SERVICES[@]}"; do
  if docker ps --format '{{.Names}}' | grep -q "^${svc}$"; then
    restored_ip=$(docker exec "$svc" curl -s --connect-timeout 10 "$TEST_ENDPOINT" 2>/dev/null || echo "UNREACHABLE")
    if [[ "$restored_ip" == "UNREACHABLE" ]]; then
      yellow "[WARN] $svc: still unreachable after unpause (VPN may need more time)"
    else
      green "[OK] $svc: connectivity restored — $restored_ip"
    fi
  fi
done
echo ""

echo "=============================================="
echo "  Kill Switch Test Complete"
echo "=============================================="
echo ""
echo "Expected results:"
echo "  Phase 1: All services share same VPN IP  ✅"
echo "  Phase 2: All services lose connectivity   ✅  (kill switch)"
echo "  Phase 3: All services regain connectivity ✅"
