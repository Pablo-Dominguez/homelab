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
        AUTH_FAIL=$((AUTH_FAIL + 1))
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
        AUTH_FAIL=$((AUTH_FAIL + 1))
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

# Comet uses its own PUBLIC_API_TOKEN (/s/<token>/...) instead of HTTP basic
# auth, because Stremio addon fetches cannot send an Authorization header.
if [ -n "$STREMIO_JACKETT_DOMAIN" ]; then
  echo "--- Comet (Jackett addon) ---"
  COMET_URL="https://${STREMIO_JACKETT_DOMAIN}"
  echo "  URL: $COMET_URL"

  echo -n "  Addon manifest without token: "
  comet_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 \
    "${COMET_URL}/manifest.json" 2>/dev/null || echo "ERR")
  if [[ "$comet_code" == "404" ]]; then
    green "404 ✅ (token gate active — addon not served outside /s/<token>)"
  else
    red "$comet_code ⚠️ (expected 404 — PUBLIC_API_TOKEN gate may be missing!)"
    AUTH_FAIL=$((AUTH_FAIL + 1))
  fi

  if [ -n "${PUBLIC_API_TOKEN:-}" ]; then
    echo -n "  Tokenized manifest:           "
    tok_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 \
      "${COMET_URL}/s/${PUBLIC_API_TOKEN}/manifest.json" 2>/dev/null || echo "ERR")
    if [[ "$tok_code" == "200" ]]; then
      green "200 ✅ (token accepted)"
    else
      red "$tok_code ⚠️ (expected 200 — check PUBLIC_API_TOKEN)"
      AUTH_FAIL=$((AUTH_FAIL + 1))
    fi
  else
    yellow "  (PUBLIC_API_TOKEN not set — skipping tokenized manifest check)"
  fi

  echo -n "  /configure password form:     "
  configure_body=$(curl -s -k --connect-timeout 5 "${COMET_URL}/configure" 2>/dev/null || true)
  if echo "$configure_body" | grep -q "Configure Password"; then
    green "login page present ✅"
  else
    red "no password form ⚠️ (CONFIGURE_PAGE_PASSWORD may be unset)"
    AUTH_FAIL=$((AUTH_FAIL + 1))
  fi
  echo ""
fi

# Stremio streaming API (11470) is fetched by the player itself (`<video>`/HLS,
# /stats.json, /opensubHash); those requests cannot send HTTP basic auth, so the
# router uses an IP allowlist (LAN + WireGuard) instead of `auth`.
if [ -n "$STREAMING_DOMAIN" ]; then
  echo "--- Stremio API (streaming server) ---"
  api_url="https://${STREAMING_DOMAIN}/settings"
  echo "  URL: $api_url"
  echo -n "  Settings endpoint:            "
  api_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 "$api_url" 2>/dev/null || echo "ERR")
  case "$api_code" in
    200)
      green "200 ✅ (reachable — player can stream; IP allowlist, not basic auth)"
      ;;
    401)
      red "401 ❌ basic auth is on this router — playback will fail for Stremio clients"
      AUTH_FAIL=$((AUTH_FAIL + 1))
      ;;
    403)
      yellow "403 (blocked — this host is not in the LAN/WireGuard allowlist)"
      ;;
    ERR|000)
      yellow "Unreachable ⚠️"
      ;;
    *)
      yellow "$api_code (unexpected)"
      ;;
  esac
  echo ""
fi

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
    AUTH_FAIL=$((AUTH_FAIL + 1))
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
