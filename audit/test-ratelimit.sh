#!/usr/bin/env bash
# test-ratelimit.sh — Verify Traefik rate limiting works
#
# Sends a burst of requests and verifies the rate limiter kicks in
# with 429 Too Many Requests responses.
#
# Usage: ./test-ratelimit.sh [TARGET_URL]

set -euo pipefail

TARGET="${1:-https://localhost}"
RATE_LIMIT_AVG="${RATE_LIMIT_AVG:-20}"
RATE_LIMIT_BURST="${RATE_LIMIT_BURST:-50}"
TEST_COUNT="${TEST_COUNT:-60}"

red()   { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

echo "=============================================="
echo "  Rate Limiting Test"
echo "  $(date)"
echo "=============================================="
echo ""
echo "Target:     $TARGET"
echo "Avg limit:  $RATE_LIMIT_AVG req/s"
echo "Burst:      $RATE_LIMIT_BURST"
echo "Test count: $TEST_COUNT requests"
echo ""

echo "[*] Sending $TEST_COUNT requests rapidly..."
echo ""

COUNT_200=0
COUNT_429=0
COUNT_OTHER=0
START_TIME=$(date +%s%N)

for i in $(seq 1 $TEST_COUNT); do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    --connect-timeout 3 \
    -k "$TARGET" 2>/dev/null || echo "000")

  case "$HTTP_CODE" in
    200|301|302|401|403) COUNT_200=$((COUNT_200 + 1)) ;;  # Normal responses (401= auth required, that's expected)
    429) COUNT_429=$((COUNT_429 + 1)) ;;
    *) COUNT_OTHER=$((COUNT_OTHER + 1)) ;;
  esac

  # Progress indicator every 10 requests
  if [ $((i % 10)) -eq 0 ]; then
    echo "  Sent $i/$TEST_COUNT requests..."
  fi
done

END_TIME=$(date +%s%N)
ELAPSED_MS=$(( (END_TIME - START_TIME) / 1000000 ))
ELAPSED_SEC=$(echo "scale=2; $ELAPSED_MS / 1000" | bc 2>/dev/null || echo "$((ELAPSED_MS / 1000))")

echo ""
echo "--- Results ---"
echo "  Time elapsed:   ${ELAPSED_SEC}s"
echo "  Normal (2xx/3xx/401): $COUNT_200"
echo "  Rate limited (429):   $COUNT_429"
echo "  Other/errors:         $COUNT_OTHER"
echo ""

# Analysis
if [ "$COUNT_429" -gt 0 ]; then
  green "✅ Rate limiting is active — $COUNT_429 requests returned 429"
  echo "   This means the rate limiter kicked in during the burst."
else
  yellow "⚠️  No 429 responses — rate limiter may not be configured"
  echo "   or the burst didn't exceed the configured limits."
  echo ""
  echo "   Check Traefik configuration:"
  echo "   - Rate limit middleware should be in router chain"
  echo "   - Verify: avg=${RATE_LIMIT_AVG}, burst=${RATE_LIMIT_BURST}"
fi
echo ""

# Calculate actual request rate
if command -v bc &>/dev/null && [[ "$ELAPSED_MS" -gt 0 ]]; then
  RATE=$(echo "scale=1; $TEST_COUNT / ($ELAPSED_MS / 1000)" | bc)
  echo "  Actual request rate: ${RATE} req/s"
  echo "  Configured limit:    ${RATE_LIMIT_AVG} req/s (burst: ${RATE_LIMIT_BURST})"
fi

echo ""
echo "=============================================="
echo "  Rate Limit Test Complete"
echo "=============================================="
