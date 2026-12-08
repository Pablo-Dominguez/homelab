#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "price-fetcher"
log_header "Price Fetcher (Yahoo Finance → Beancount)"

check_container_running "price-fetcher"
PRICES_FILE="$REPO_ROOT/bean_folder/prices.bean"
check_file_exists "$PRICES_FILE"
check_file_modified_within "$PRICES_FILE" 25
check_file_owner "$PRICES_FILE" "1000\|user"

log_info "Checking for recent price entries..."
if [ -f "$PRICES_FILE" ]; then
    recent_price=$(grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} price' "$PRICES_FILE" 2>/dev/null | tail -5)
    if [ -n "$recent_price" ]; then
        log_pass "Recent price entries found:"
        echo "$recent_price" | while read -r line; do log_info "  $line"; done
    else
        log_fail "No valid price entries found in prices.bean"
    fi
fi

log_info "Checking prices.bean syntax..."
if [ -f "$PRICES_FILE" ]; then
    price_count=$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2} price' "$PRICES_FILE" 2>/dev/null)
    [ "$price_count" -gt 0 ] && log_pass "prices.bean has $price_count price entries" || log_fail "prices.bean has no valid entries"
fi

log_info "Checking expected fund tickers..."
if [ -f "$PRICES_FILE" ]; then
    for fund in MSCIG VSC VEU; do
        grep -q "$fund" "$PRICES_FILE" 2>/dev/null && log_pass "Fund $fund present in prices" || log_skip "Fund $fund not found yet"
    done
fi

log_info "Checking pricehist installation..."
docker_exec price-fetcher pip show pricehist 2>/dev/null | grep -q 'Name: pricehist' && log_pass "pricehist package installed" || log_skip "pricehist not found"

# The loop must be the script that never truncates prices.bean before a fetch
# succeeds (Yahoo answers this host with bursts of HTTP 429, and a bare
# `pricehist ... > prices.bean` leaves an empty -- gitignored, unrecoverable --
# ledger behind). A container still running the old one-liner says so here.
log_info "Checking the fetch loop is fetch-prices.sh..."
fetch_cmd=$(docker_cmd inspect price-fetcher --format '{{json .Config.Cmd}}' 2>/dev/null)
case "$fetch_cmd" in
    *fetch-prices.sh*)
        log_pass "price-fetcher runs /opt/price-fetcher/fetch-prices.sh"
        ;;
    "")
        log_skip "could not read the container command"
        ;;
    *)
        log_fail "price-fetcher still runs the old inline command: $fetch_cmd"
        ;;
esac

# A failed fetch now keeps the previous file, so a leftover temp file would mean
# a cycle died mid-write (a killed container, typically). Worth surfacing.
if [ -f "$PRICES_FILE" ]; then
    leftovers=$(ls -A "$(dirname "$PRICES_FILE")" 2>/dev/null | grep -c '^\.prices\.bean\.')
    [ "$leftovers" -eq 0 ] && log_pass "no stray .prices.bean.* temp files" \
        || log_fail "$leftovers stray .prices.bean.* temp file(s) left in bean_folder"
fi

print_summary
