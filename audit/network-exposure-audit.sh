#!/usr/bin/env bash
# network-exposure-audit.sh — Master network exposure audit
#
# Runs all network exposure checks:
#   E.1 — Internal port scan
#   E.2 — External port scan (instructions)
#   E.3 — Traefik router audit
#
# Usage: ./network-exposure-audit.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }

PASS=0
FAIL=0

run_test() {
  local name="$1"
  local script="$2"

  echo ""
  echo "============================================"
  echo "  RUNNING: $name"
  echo "============================================"
  echo ""

  if [ -x "$SCRIPT_DIR/$script" ]; then
    if bash "$SCRIPT_DIR/$script"; then
      PASS=$((PASS + 1))
      green "  ✅ $name — COMPLETE"
    else
      FAIL=$((FAIL + 1))
      red "  ❌ $name — FAILED"
    fi
  else
    echo "  ⏭️  $script not found — SKIPPED"
  fi
}

echo "=============================================="
echo "  Network Exposure Audit"
echo "  $(date)"
echo "=============================================="
echo ""

run_test "Internal Port Scan"        "scan-internal-ports.sh"
run_test "External Port Scan"        "scan-external-ports.sh"
run_test "Traefik Router Audit"      "audit-traefik-routers.sh"

echo ""
echo "=============================================="
echo "  Network Exposure Audit — Complete"
echo "=============================================="
echo "  Completed: $PASS"
echo "  Failed:    $FAIL"
echo ""
echo "⚠️  Remember: E.2 (external port scan) MUST be run from"
echo "   OUTSIDE your LAN for accurate results."
