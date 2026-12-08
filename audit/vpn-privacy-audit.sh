#!/usr/bin/env bash
# vpn-privacy-audit.sh — Master VPN/ISP privacy audit script
#
# Runs all VPN leak verification tests in sequence:
#   C.1 — Kill switch test
#   C.2 — DNS leak test
#   C.3 — Traffic egress verification
#   C.4 — IPv6 leak test
#   C.5 — Gluetun firewall rules audit
#   C.7 — VPN IP verification
#
# Usage: ./vpn-privacy-audit.sh [--quick]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }

QUICK_FLAG=""
[[ "${1:-}" == "--quick" ]] && QUICK_FLAG="--quick"

PASS=0
FAIL=0
SKIP=0

run_test() {
  local name="$1"
  local script="$2"
  local extra_args="${3:-}"

  echo ""
  echo "============================================"
  echo "  RUNNING: $name"
  echo "============================================"
  echo ""

  if [ -x "$SCRIPT_DIR/$script" ]; then
    if bash "$SCRIPT_DIR/$script" $extra_args; then
      PASS=$((PASS + 1))
      green "  ✅ $name — PASSED"
    else
      FAIL=$((FAIL + 1))
      red "  ❌ $name — FAILED (exit code: $?)"
    fi
  else
    SKIP=$((SKIP + 1))
    echo "  ⏭️  $script not found or not executable — SKIPPED"
  fi
}

echo "=============================================="
echo "  VPN Privacy & ISP Leak Audit"
echo "  $(date)"
echo "=============================================="
echo ""
echo "This audit verifies that all media/torrent traffic is"
echo "hidden from your ISP by the Gluetun VPN tunnel."
echo ""
echo "⚠️  This audit REQUIRES the stack to be running with"
echo "   gluetun healthy. Some tests need sudo for tcpdump."
echo ""

run_test "VPN IP Verification"         "verify-vpn-ip.sh"
run_test "Gluetun Firewall Audit"      "audit-gluetun-firewall.sh"
run_test "IPv6 Leak Test"              "test-ipv6-leak.sh"
run_test "DNS Leak Test"               "test-dns-leak.sh"
run_test "Traffic Egress Verification" "test-traffic-egress.sh" "$QUICK_FLAG"
run_test "VPN Kill Switch Test"        "test-vpn-killswitch.sh"

echo ""
echo "=============================================="
echo "  VPN Privacy Audit — Results"
echo "=============================================="
echo "  Passed:  $PASS"
echo "  Failed:  $FAIL"
echo "  Skipped: $SKIP"
echo ""

if [ $FAIL -gt 0 ]; then
  red "⚠️  $FAIL test(s) failed — ISP privacy may be compromised!"
  echo "    Review the failed tests above and check gluetun configuration."
  exit 1
else
  green "✅ All tests passed — VPN privacy controls are working"
fi
