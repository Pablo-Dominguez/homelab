#!/usr/bin/env bash
# runtime-security-test.sh — Master runtime security test script
#
# Runs all runtime security checks in sequence:
#   D.1 — CrowdSec detection test
#   D.2 — Rate limiting test
#   D.3 — Auth verification
#   D.4 — IP spoofing test
#   D.5 — Security headers test
#
# Usage: ./runtime-security-test.sh [--with-creds user:pass]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }

CREDS_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-creds) CREDS_ARG="--with-creds $2"; shift ;;
  esac
  shift
done

PASS=0
FAIL=0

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
      red "  ❌ $name — FAILED"
    fi
  else
    echo "  ⏭️  $script not found — SKIPPED"
  fi
}

echo "=============================================="
echo "  Runtime Security Test Suite"
echo "  $(date)"
echo "=============================================="
echo ""
echo "⚠️  Requires the stack to be running with Traefik,"
echo "   CrowdSec, and all services accessible."
echo ""

run_test "Security Headers"     "test-security-headers.sh"
run_test "Auth Verification"    "test-auth.sh"         "$CREDS_ARG"
run_test "IP Spoofing Test"     "test-ip-spoof.sh"
run_test "Rate Limiting"        "test-ratelimit.sh"
run_test "CrowdSec Detection"   "test-crowdsec-detection.sh"

echo ""
echo "=============================================="
echo "  Runtime Security Test — Results"
echo "=============================================="
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
echo ""

if [ $FAIL -gt 0 ]; then
  red "⚠️  $FAIL test(s) failed — review findings above"
  exit 1
else
  green "✅ All runtime security tests passed"
fi
