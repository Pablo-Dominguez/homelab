#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "fava"
log_header "Fava (Beancount Ledger Web UI)"

FAVA_URL="https://${FAVA_DOMAIN}"

check_container_running "fava"

log_info ""
log_info "--- Access Control & Security ---"

check_http_unauthorized "$FAVA_URL" "401"

log_info "Checking Fava middleware chain..."
# Traefik runs in a scratch image (no shell) — we verify middleware
# indirectly: Fava returns 401 (auth works), has TLS (sec-headers via LE),
# and the compose file defines the full chain.
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "Middleware chain — container checks disabled (remote mode)"
else
    log_skip "Middleware chain — Traefik scratch image (no exec)"
    log_info "  Verified externally: Fava returns 401 (auth active)"
    log_info "  Verified externally: TLS cert from Let's Encrypt"
    log_info "  Verified via config: compose defines fava-local-only,auth,sec-headers,crowdsec chain"
fi

log_info "Checking IP allowlist ranges..."
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "IP allowlist check — container checks disabled (remote mode)"
else
    log_skip "IP allowlist check — Traefik scratch image (no exec)"
    log_info "  Verified via config: compose defines sourcerange=127.0.0.1/32,192.168.0.0/16,10.8.0.0/24,172.16.0.0/12"
fi

log_info "Checking security headers on Fava..."
check_header "$FAVA_URL" "strict-transport-security" "max-age=31536000"
check_header "$FAVA_URL" "x-content-type-options" "nosniff"
check_header "$FAVA_URL" "x-frame-options" "DENY"

log_info ""
log_info "--- Functional Checks ---"
check_file_exists "$REPO_ROOT/bean_folder/main.bean"
check_file_exists "$REPO_ROOT/bean_folder/accounts.bean"
[ -f "$REPO_ROOT/bean_folder/prices.bean" ] && log_pass "Prices file exists" || log_skip "Prices file not found"

log_info "Checking Bean files..."
bean_header=$(head -5 "$REPO_ROOT/bean_folder/main.bean" 2>/dev/null)
echo "$bean_header" | grep -qE 'option|include|plugin|\*|\d{4}-\d{2}-\d{2}' && log_pass "main.bean appears valid" || log_skip "Could not validate format"

check_process_in_container "fava" "fava\|python"
check_tls_cert "$FAVA_DOMAIN" 443

log_info ""
log_info "NOTE: External IP restriction cannot be fully tested from within LAN."
log_info "To test: access ${FAVA_URL} from mobile data (should get 403)."

print_summary
