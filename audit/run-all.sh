#!/usr/bin/env bash
# run-all.sh — Master audit runner
#
# Executes all 5 audit tracks in sequence:
#   Track A — CVE scanning
#   Track B — Config hardening (dry run by default)
#   Track C — VPN privacy / ISP leak
#   Track D — Runtime security tests
#   Track E — Network exposure audit
#
# Usage:
#   ./run-all.sh                        # Full audit (dry run for Track B)
#   ./run-all.sh --apply                # Apply config fixes too
#   ./run-all.sh --quick                # Skip CVE scan (faster)
#   ./run-all.sh --track c              # Run only Track C (VPN privacy)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

APPLY_FLAG=""
QUICK_FLAG=""
SELECTED_TRACK=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)  APPLY_FLAG="--apply" ;;
    --quick)  QUICK_FLAG="--quick" ;;
    --track)  SELECTED_TRACK="$2"; shift ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
  shift
done

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
bold()  { echo -e "\033[1m$*\033[0m"; }

echo "============================================================"
echo "  HOMELAB SECURITY AUDIT"
echo "  $(date)"
echo "============================================================"
echo ""

echo "This audit covers:"
echo "  A. CVE scanning — container image vulnerabilities"
echo "  B. Config hardening — apply security fixes from open findings"
echo "  C. VPN privacy — ISP leak verification (kill switch, DNS, IPv6)"
echo "  D. Runtime security — auth, rate limiting, CrowdSec, headers"
echo "  E. Network exposure — port scan, router audit"
echo ""

# Prerequisites
echo "--- Prerequisites ---"
echo ""

if docker ps &>/dev/null; then
  green "✅ Docker is running"
else
  red "❌ Docker is not running — some tests will fail"
fi

if docker ps --format '{{.Names}}' | grep -q "^gluetun$"; then
  healthy=$(docker inspect gluetun --format '{{.State.Health.Status}}' 2>/dev/null || echo "unknown")
  case "$healthy" in
    healthy) green "✅ Gluetun is healthy (VPN up)" ;;
    *) yellow "⚠️  Gluetun status: $healthy (some tests may fail)" ;;
  esac
else
  yellow "⚠️  Gluetun not running — Track C (VPN privacy) will skip"
fi

echo ""

PASS=0
FAIL=0
SKIP=0

run_track() {
  local name="$1"
  local script="$2"
  local extra_args="${3:-}"

  echo ""
  bold "============================================================"
  bold "  TRACK: $name"
  bold "============================================================"
  echo ""

  if [ -x "$SCRIPT_DIR/$script" ]; then
    if bash "$SCRIPT_DIR/$script" $extra_args; then
      ((PASS++))
      green "✅ Track complete: $name"
    else
      ((FAIL++))
      red "❌ Track failed: $name"
    fi
  else
    ((SKIP++))
    echo "⏭️  $script not found — SKIPPED"
  fi
}

# --- Track A: CVE Scanning ---
if [[ -z "$SELECTED_TRACK" || "$SELECTED_TRACK" == "a" ]]; then
  if [[ -n "$QUICK_FLAG" ]]; then
    echo "⏭️  Skipping Track A (--quick mode)"
    ((SKIP++))
  else
    run_track "A: CVE Scanning" "cve-scan.sh"
  fi
fi

# --- Track B: Config Hardening ---
if [[ -z "$SELECTED_TRACK" || "$SELECTED_TRACK" == "b" ]]; then
  run_track "B: Config Hardening" "harden-config.sh" "$APPLY_FLAG"
fi

# --- Track C: VPN Privacy ---
if [[ -z "$SELECTED_TRACK" || "$SELECTED_TRACK" == "c" ]]; then
  run_track "C: VPN Privacy / ISP Leak" "vpn-privacy-audit.sh" "$QUICK_FLAG"
fi

# --- Track D: Runtime Security ---
if [[ -z "$SELECTED_TRACK" || "$SELECTED_TRACK" == "d" ]]; then
  run_track "D: Runtime Security" "runtime-security-test.sh"
fi

# --- Track E: Network Exposure ---
if [[ -z "$SELECTED_TRACK" || "$SELECTED_TRACK" == "e" ]]; then
  run_track "E: Network Exposure" "network-exposure-audit.sh"
fi

echo ""
echo "============================================================"
bold "  AUDIT COMPLETE"
echo "============================================================"
echo "  Tracks passed:  $PASS"
echo "  Tracks failed:  $FAIL"
echo "  Tracks skipped: $SKIP"
echo ""

if [ $FAIL -gt 0 ]; then
  red "⚠️  $FAIL track(s) failed — review output above"
  echo ""
  echo "For detailed findings, see:"
  echo "  ../SECURITY.md          — Overall security posture"
  echo "  ../SECURITY_AUDIT.md    — Detailed exposure analysis"
  echo "  ../SECURITY_CVE_TRACKER.md — CVE tracking"
  echo "  ../vulnerabilities-report.txt — Latest CVE scan"
  exit 1
else
  green "✅ All audit tracks completed successfully"
fi
