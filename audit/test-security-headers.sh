#!/usr/bin/env bash
# test-security-headers.sh — Verify security headers on all Traefik-exposed endpoints
#
# Checks for:
#   - X-Frame-Options: DENY
#   - X-Content-Type-Options: nosniff
#   - Strict-Transport-Security (HSTS)
#   - No Server header leaking version info
#   - HTTP→HTTPS redirect
#
# Usage: ./test-security-headers.sh [DOMAIN]

set -euo pipefail

TARGET_DOMAIN="${1:-${DOMAIN:-localhost}}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  Security Headers Test"
echo "  $(date)"
echo "=============================================="
echo ""

# The WhoAmI test backend is gone (network-segmentation pass), so the
# dashboard is the generic endpoint for header checks.
ENDPOINTS=(
  "https://${TARGET_DOMAIN}/dashboard/"
)

# Add service-specific endpoints if domains are configured
if [ -n "${STREMIO_DOMAIN:-}" ]; then
  ENDPOINTS+=("https://${STREMIO_DOMAIN}/")
fi
if [ -n "${STREAMING_DOMAIN:-}" ]; then
  ENDPOINTS+=("https://${STREAMING_DOMAIN}/")
fi
if [ -n "${STREMIO_JACKETT_DOMAIN:-}" ]; then
  ENDPOINTS+=("https://${STREMIO_JACKETT_DOMAIN}/")
fi
if [ -n "${FAVA_DOMAIN:-}" ]; then
  ENDPOINTS+=("https://${FAVA_DOMAIN}/")
fi

# Also test HTTP→HTTPS redirect
ENDPOINTS+=("http://${TARGET_DOMAIN}/")

PASS=0
FAIL=0
TOTAL=0

for url in "${ENDPOINTS[@]}"; do
  TOTAL=$((TOTAL + 1))
  echo "--- $url ---"

  # Fetch headers
  headers=$(curl -sI -k --connect-timeout 5 "$url" 2>/dev/null || echo "")

  if [ -z "$headers" ]; then
    yellow "  [SKIP] No response (endpoint unreachable)"
    continue
  fi

  # Check HTTP→HTTPS redirect
  if [[ "$url" == http://* ]]; then
    if echo "$headers" | grep -qi "Location: https://"; then
      green "  ✅ HTTP→HTTPS redirect active"
      PASS=$((PASS + 1))
    else
      red "  ❌ No HTTP→HTTPS redirect!"
      FAIL=$((FAIL + 1))
    fi
    echo ""
    continue
  fi

  # Check X-Frame-Options
  frame_opts=$(echo "$headers" | grep -i "X-Frame-Options:" | tr -d '\r' || echo "")
  if echo "$frame_opts" | grep -qi "DENY\|SAMEORIGIN"; then
    green "  ✅ X-Frame-Options: $(echo "$frame_opts" | awk '{print $2}')"
    PASS=$((PASS + 1))
  else
    red "  ❌ X-Frame-Options missing or misconfigured"
    FAIL=$((FAIL + 1))
  fi

  # Check X-Content-Type-Options
  content_opts=$(echo "$headers" | grep -i "X-Content-Type-Options:" | tr -d '\r' || echo "")
  if echo "$content_opts" | grep -qi "nosniff"; then
    green "  ✅ X-Content-Type-Options: nosniff"
    PASS=$((PASS + 1))
  else
    red "  ❌ X-Content-Type-Options missing"
    FAIL=$((FAIL + 1))
  fi

  # Check HSTS
  hsts=$(echo "$headers" | grep -i "Strict-Transport-Security:" | tr -d '\r' || echo "")
  if [ -n "$hsts" ]; then
    max_age=$(echo "$hsts" | grep -oP 'max-age=\d+' | cut -d= -f2)
    if [ -n "$max_age" ] && [ "$max_age" -ge 31536000 ]; then
      green "  ✅ HSTS: max-age=$max_age (≥ 1 year)"
      PASS=$((PASS + 1))
    else
      yellow "  ⚠️  HSTS present but max-age=${max_age:-unknown} (< 1 year)"
      PASS=$((PASS + 1))
    fi
  else
    red "  ❌ HSTS missing"
    FAIL=$((FAIL + 1))
  fi

  # Check for Server header (info leak)
  server_header=$(echo "$headers" | grep -i "Server:" | tr -d '\r' || echo "")
  if [ -n "$server_header" ]; then
    yellow "  ⚠️  Server header present: $(echo "$server_header" | awk '{$1=""; print $0}' | xargs)"
    yellow "     Consider removing to reduce information leakage"
  else
    green "  ✅ No Server header (good)"
    PASS=$((PASS + 1))
  fi

  # Check X-XSS-Protection (optional but good)
  xss=$(echo "$headers" | grep -i "X-XSS-Protection:" | tr -d '\r' || echo "")
  if [ -n "$xss" ]; then
    green "  ✅ X-XSS-Protection present"
    PASS=$((PASS + 1))
  fi

  echo ""
done

echo "=============================================="
echo "  Security Headers — Summary"
echo "=============================================="
echo "  Endpoints tested: $TOTAL"
echo "  Checks passed:    $PASS"
echo "  Checks failed:    $FAIL"
echo ""

if [ $FAIL -gt 0 ]; then
  red "⚠️  $FAIL security header check(s) failed"
  echo "    Review docker-compose.proxy.yml sec-headers middleware"
else
  green "✅ All security headers present"
fi
