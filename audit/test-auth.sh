#!/usr/bin/env bash
# test-auth.sh — Verify authentication on all Traefik-exposed routers
#
# Tests:
#   1. Unauthenticated requests → 401 Unauthorized
#   2. Authenticated requests → 200 OK
#   3. Fava IP allowlist enforcement
#
# Usage: ./test-auth.sh [--with-creds user:pass]

set -euo pipefail

# Domains from .env (set these manually or via environment)
STREMIO_DOMAIN="${STREMIO_DOMAIN:-}"
STREAMING_DOMAIN="${STREAMING_DOMAIN:-}"
STREMIO_JACKETT_DOMAIN="${STREMIO_JACKETT_DOMAIN:-}"
FAVA_DOMAIN="${FAVA_DOMAIN:-}"
DOMAIN="${DOMAIN:-}"
DASHBOARD_HOST="${DASHBOARD_HOST:-}"

CREDS="${1:-}"
if [[ "$CREDS" == "--with-creds" ]]; then
  CREDS="$2"
fi

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  Auth Verification Test"
echo "  $(date)"
echo "=============================================="
echo ""

# Build list of endpoints to test
ENDPOINTS=()

# Traefik dashboard
if [ -n "$DOMAIN" ]; then
  ENDPOINTS+=("https://${DOMAIN}/dashboard/|Traefik Dashboard|yes")
fi

# Stremio Web UI
if [ -n "$STREMIO_DOMAIN" ]; then
  ENDPOINTS+=("https://${STREMIO_DOMAIN}/|Stremio Web UI|yes")
fi

# Stremio API
if [ -n "$STREAMING_DOMAIN" ]; then
  ENDPOINTS+=("https://${STREAMING_DOMAIN}/|Stremio API|yes")
fi

# Comet
if [ -n "$STREMIO_JACKETT_DOMAIN" ]; then
  ENDPOINTS+=("https://${STREMIO_JACKETT_DOMAIN}/|Comet (Jackett addon)|yes")
fi

# Fava
if [ -n "$FAVA_DOMAIN" ]; then
  ENDPOINTS+=("https://${FAVA_DOMAIN}/|Fava (finance)|yes")
fi

# WhoAmI
if [ -n "$DOMAIN" ]; then
  ENDPOINTS+=("https://${DOMAIN}/whoami|WhoAmI (test)|yes")
fi

if [ ${#ENDPOINTS[@]} -eq 0 ]; then
  yellow "[WARN] No domains configured. Set DOMAIN, STREMIO_DOMAIN, etc. env vars."
  echo ""
  echo "Running with localhost for basic checks..."
  ENDPOINTS+=("https://localhost/whoami|WhoAmI (localhost)|yes")
fi

AUTH_OK=0
AUTH_FAIL=0

for entry in "${ENDPOINTS[@]}"; do
  IFS='|' read -r url name expects_auth <<< "$entry"

  echo "--- $name ---"
  echo "  URL: $url"

  # Test 1: Unauthenticated
  echo -n "  Without credentials: "
  unauth_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 "$url" 2>/dev/null || echo "ERR")
  case "$unauth_code" in
    401)
      green "401 Unauthorized ✅"
      ;;
    403)
      green "403 Forbidden ✅ (blocked by CrowdSec or IP allowlist)"
      ;;
    ERR|000)
      yellow "Unreachable ⚠️ (service may be down)"
      ;;
    *)
      if [[ "$expects_auth" == "yes" ]]; then
        red "$unauth_code ⚠️ (expected 401, auth may be missing!)"
        ((AUTH_FAIL++))
      else
        green "$unauth_code ✅ (no auth expected)"
      fi
      ;;
  esac

  # Test 2: With credentials (if provided)
  if [ -n "$CREDS" ]; then
    echo -n "  With credentials:    "
    auth_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 -u "$CREDS" "$url" 2>/dev/null || echo "ERR")
    case "$auth_code" in
      200|301|302|307|308)
        green "$auth_code ✅"
        ;;
      401)
        red "401 — credentials rejected ❌"
        ((AUTH_FAIL++))
        ;;
      ERR|000)
        yellow "Unreachable ⚠️"
        ;;
      *)
        yellow "$auth_code (unexpected)"
        ;;
    esac
  else
    echo "  (no credentials provided — skip authenticated test)"
  fi
  echo ""
done

# Fava IP allowlist test
if [ -n "$FAVA_DOMAIN" ]; then
  echo "--- Fava IP Allowlist Test ---"
  echo ""

  echo -n "  From whitelisted IP (192.168.1.x): "
  whitelist_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 \
    "https://${FAVA_DOMAIN}/" 2>/dev/null || echo "ERR")
  echo "$whitelist_code (expected: 401 auth required, not 403 forbidden)"

  echo -n "  With spoofed X-Forwarded-For (127.0.0.1): "
  spoof_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 \
    -H "X-Forwarded-For: 127.0.0.1" \
    "https://${FAVA_DOMAIN}/" 2>/dev/null || echo "ERR")
  if [[ "$spoof_code" == "403" ]]; then
    green "$spoof_code — blocked ✅ (cannot spoof localhost)"
  elif [[ "$spoof_code" == "200" || "$spoof_code" == "401" ]]; then
    red "$spoof_code ⚠️ (X-Forwarded-For spoof accepted — IP allowlist bypassable!)"
    ((AUTH_FAIL++))
  else
    yellow "$spoof_code"
  fi
  echo ""
fi

echo "=============================================="
echo "  Auth Test Complete"
echo "=============================================="
echo ""
echo "  Auth OK:   $AUTH_OK"
echo "  Auth FAIL: $AUTH_FAIL"
echo ""
if [ $AUTH_FAIL -gt 0 ]; then
  red "⚠️  $AUTH_FAIL auth check(s) failed — review findings above"
else
  green "✅ All auth checks passed"
fi
echo ""
echo "Tip: Run with --with-creds user:pass to test authenticated access"
