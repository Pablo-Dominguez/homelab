#!/usr/bin/env bash
# test-ip-spoof.sh — Verify X-Forwarded-For spoofing doesn't bypass IP allowlists
#
# Traefik's forwardedheaders.trustedips trusts only 127.0.0.1/32 and the Docker
# bridge range (172.16.0.0/12); LAN clients reach the `mode: host` entrypoints
# directly, so their X-Forwarded-For is ignored.
# This test verifies that Fava's IP allowlist is NOT bypassable via spoofing.
#
# Usage: ./test-ip-spoof.sh [FAVA_DOMAIN]

set -euo pipefail

FAVA_DOMAIN="${1:-${FAVA_DOMAIN:-}}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  IP Spoofing Test"
echo "  $(date)"
echo "=============================================="
echo ""

if [ -z "$FAVA_DOMAIN" ]; then
  yellow "[SKIP] No FAVA_DOMAIN configured."
  echo "  Set FAVA_DOMAIN env var or pass as argument:"
  echo "  $0 https://fava.yourdomain.com"
  exit 0
fi

echo "Target: https://${FAVA_DOMAIN}/"
echo ""

echo "[*] Fava IP allowlist: 127.0.0.1/32, 192.168.0.0/16, 10.8.0.0/24, 172.16.0.0/12"
echo ""

# Test spoofed IPs
SPOOFED_IPS=(
  "127.0.0.1"       # Localhost (should be in allowlist)
  "192.168.1.1"     # LAN (should be in allowlist)
  "10.8.0.2"        # WireGuard VPN (should be in allowlist)
  "8.8.8.8"         # External (should NOT be in allowlist)
  "1.2.3.4"         # External (should NOT be in allowlist)
  "172.16.0.1"      # Docker bridge (should be in allowlist)
)

PASS=0
FAIL=0

for spoofed_ip in "${SPOOFED_IPS[@]}"; do
  echo -n "  X-Forwarded-For: ${spoofed_ip} → "
  code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 \
    -H "X-Forwarded-For: $spoofed_ip" \
    "https://${FAVA_DOMAIN}/" 2>/dev/null || echo "ERR")

  case "$spoofed_ip" in
    127.0.0.1|192.168.*|10.8.0.*|172.16.*)
      # These IPs are in Fava's allowlist — they SHOULD be allowed
      # But they're spoofed, so ideally Traefik should NOT trust them
      # unless the request actually came from trustedips range
      if [[ "$code" == "200" || "$code" == "401" ]]; then
        yellow "$code — allowed (but spoofed! If request is from WAN, this is a bypass)"
        echo "         ⚠️  This only matters if the request originated from outside trustedips."
      elif [[ "$code" == "403" ]]; then
        green "$code — blocked (spoof rejected) ✅"
        PASS=$((PASS + 1))
      else
        yellow "$code"
      fi
      ;;
    *)
      # External IPs — should always be blocked
      if [[ "$code" == "403" ]]; then
        green "$code — blocked ✅"
        PASS=$((PASS + 1))
      elif [[ "$code" == "200" || "$code" == "401" ]]; then
        red "$code ⚠️ — external IP allowed via spoof! Fava IP allowlist BYPASSED!"
        FAIL=$((FAIL + 1))
      else
        yellow "$code"
      fi
      ;;
  esac
done

echo ""
echo "--- Direct connection (no spoofed header) ---"
echo -n "  Direct (no X-Forwarded-For): "
direct_code=$(curl -s -o /dev/null -w "%{http_code}" -k --connect-timeout 5 \
  "https://${FAVA_DOMAIN}/" 2>/dev/null || echo "ERR")
echo "$direct_code"
echo ""

echo "=============================================="
echo "  IP Spoofing Test Complete"
echo "=============================================="
echo ""
echo "Key finding (T2 from SECURITY.md):"
echo "  forwardedheaders.trustedips=127.0.0.1/32,172.16.0.0/12,192.168.0.0/16"
echo "  means ANY container on Docker/LAN can spoof X-Forwarded-For."
echo ""
echo "If external IPs (8.8.8.8, 1.2.3.4) were allowed via spoofed header,"
echo "the IP allowlist is effectively bypassed. Narrow trustedips to fix."
echo ""
echo "Results: $PASS passed, $FAIL failed"
