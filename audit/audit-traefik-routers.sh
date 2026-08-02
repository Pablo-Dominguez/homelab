#!/usr/bin/env bash
# audit-traefik-routers.sh — Audit all Traefik routers and their middleware chains
#
# Queries the Traefik API to enumerate all routers and verify:
#   - Every router has appropriate middleware chain
#   - No router is missing auth (except intentionally)
#   - All routers use TLS
#
# Usage: ./audit-traefik-routers.sh

set -euo pipefail

TRAEFIK_API="${TRAEFIK_API:-http://localhost:8080}"
SOCKET_PROXY="${SOCKET_PROXY:-docker-socket-proxy}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  Traefik Router Audit"
echo "  $(date)"
echo "=============================================="
echo ""

# Try to get routers via Traefik API
echo "[*] Attempting to query Traefik API..."

ROUTERS_JSON=""

# Method 1: Direct API call (if Traefik dashboard is accessible)
ROUTERS_JSON=$(curl -s --connect-timeout 5 "${TRAEFIK_API}/api/http/routers" 2>/dev/null || echo "")

# Method 2: Via docker exec
if [ -z "$ROUTERS_JSON" ] || echo "$ROUTERS_JSON" | grep -q "404\|error"; then
  echo "  Direct API query failed, trying via docker exec..."
  ROUTERS_JSON=$(docker exec traefik wget -qO- "http://localhost:8080/api/http/routers" 2>/dev/null || echo "")
fi

if [ -z "$ROUTERS_JSON" ] || echo "$ROUTERS_JSON" | grep -q "404\|error"; then
  yellow "[WARN] Could not query Traefik API."
  echo ""
  echo "  Ensure Traefik's API is enabled (--api.dashboard=true)"
  echo "  Try accessing: http://localhost:8080/api/http/routers"
  echo ""
  echo "  Falling back to compose file analysis..."
  echo ""

  # Fallback: analyze compose labels
  echo "--- Routers from compose files ---"
  echo ""

  # Extract router definitions from compose files
  for compose_file in ../docker-compose.proxy.yml ../docker-compose.vpn.yml ../docker-compose.media.yml ../docker-compose.services.yml; do
    if [ -f "$compose_file" ]; then
      echo "  From $(basename "$compose_file"):"
      grep -h "traefik.http.routers\." "$compose_file" 2>/dev/null | grep "rule=" | while read -r line; do
        router=$(echo "$line" | grep -oP 'routers\.\K[^.]+')
        rule=$(echo "$line" | grep -oP 'rule=Host\(`\K[^`]+')
        middlewares=$(grep -h "routers\.${router}\.middlewares" "$compose_file" 2>/dev/null | grep -oP 'middlewares=\K[^"]+' || echo "none")
        printf "    %-20s → %-40s middlewares: %s\n" "$router" "$rule" "$middlewares"
      done
      echo ""
    fi
  done

  exit 0
fi

# Parse Traefik API JSON response
echo ""
echo "--- Active Routers ---"
echo ""

echo "$ROUTERS_JSON" | python3 -c "
import json, sys

try:
    routers = json.load(sys.stdin)
except:
    print('Could not parse API response')
    sys.exit(1)

for router in routers:
    name = router.get('name', 'unknown')
    rule = router.get('rule', 'no rule')
    entrypoints = router.get('entryPoints', [])
    tls = router.get('tls', {})
    middlewares = router.get('middlewares', [])
    service = router.get('service', 'unknown')

    has_tls = bool(tls)
    has_auth = any('auth' in m.lower() for m in middlewares)
    has_crowdsec = any('crowdsec' in m.lower() for m in middlewares)
    has_ratelimit = any('ratelimit' in m.lower() for m in middlewares)
    has_headers = any('headers' in m.lower() for m in middlewares)
    has_ipallowlist = any('ipallowlist' in m.lower() or 'local' in m.lower() for m in middlewares)

    print(f'Router: {name}')
    print(f'  Rule:        {rule}')
    print(f'  TLS:         {\"✅\" if has_tls else \"❌\"}')
    print(f'  Auth:        {\"✅\" if has_auth else \"❌ NO AUTH!\"}')
    print(f'  CrowdSec:    {\"✅\" if has_crowdsec else \"⚠️\"}')
    print(f'  Rate Limit:  {\"✅\" if has_ratelimit else \"⚠️\"}')
    print(f'  Sec Headers: {\"✅\" if has_headers else \"⚠️\"}')
    print(f'  IP Allowlist:{\"✅\" if has_ipallowlist else \"—\"}')
    print(f'  Middlewares: {middlewares if middlewares else \"NONE\"}')
    print(f'  Service:     {service}')
    print()
" 2>/dev/null || echo "  Could not parse JSON — API response may be in unexpected format"

echo "=============================================="
echo "  Router Audit Complete"
echo "=============================================="
echo ""
echo "Expected: Every router should have: TLS + Auth + CrowdSec + RateLimit + SecHeaders"
echo "Fava additionally requires: IP Allowlist"
