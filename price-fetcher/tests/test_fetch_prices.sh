#!/bin/sh
# Offline checks for price-fetcher/fetch-prices.sh (no network, no Docker).
#
#   sh price-fetcher/tests/test_fetch_prices.sh
#
# `pricehist` is replaced by a stub, so the interesting case -- Yahoo answering
# HTTP 429 and *not* being allowed to destroy the ledger of prices -- is
# reproduced without touching the real bean_folder.  Not wired into
# start-homelab.sh; tests/status/ covers the deployed containers instead.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FETCH=${FETCH_SCRIPT:-$SCRIPT_DIR/../fetch-prices.sh}

failures=0
check() {
    name=$1
    condition=$2
    detail=${3:-}
    if [ "$condition" = 1 ]; then
        printf 'PASS %s\n' "$name"
    else
        failures=$((failures + 1))
        printf 'FAIL %s %s\n' "$name" "$detail"
    fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

data="$work/data"
stub_dir="$work/bin"
mkdir -p "$data" "$stub_dir"

# Stub upstream: two price lines per symbol for `ok`, the 429 text for `fail`,
# exit 0 with no output for `empty` (pricehist does that after an error page,
# which is why the script checks for price lines), and one 429 then `ok` for
# `once`.
cat >"$stub_dir/pricehist" <<'STUB'
#!/bin/sh
base=""
while [ $# -gt 0 ]; do
    case "$1" in
        --fmt-base)
            base=$2
            shift 2
            ;;
        *) shift ;;
    esac
done
mode=$(cat "$STUB_DIR/mode" 2>/dev/null || echo ok)
case "$mode" in
    fail)
        echo "429 Too Many Requests" >&2
        exit 1
        ;;
    empty)
        exit 0
        ;;
    once)
        if [ ! -e "$STUB_DIR/failed" ]; then
            : >"$STUB_DIR/failed"
            echo "429 Too Many Requests" >&2
            exit 1
        fi
        ;;
esac
printf '2026-03-03 price %s 10.5 EUR\n2026-03-04 price %s 10.6 EUR\n' "$base" "$base"
STUB
chmod 0755 "$stub_dir/pricehist"

# One cycle at most and no real sleeping by default: the loop body is what is
# under test.  MAX_CYCLES / ATTEMPT_SLEEPS are plain shell variables so they do
# not have to survive a command prefix on a function call.
MAX_CYCLES=1
ATTEMPT_SLEEPS=0
status=0

run() {
    STUB_DIR="$stub_dir" \
        PRICES_DIR="$data" \
        PRICEHIST_BIN="$stub_dir/pricehist" \
        PRICES_MAX_CYCLES="$MAX_CYCLES" \
        PRICES_ATTEMPT_SLEEPS="$ATTEMPT_SLEEPS" \
        PRICES_RETRY_SLEEP=0 \
        PRICES_CYCLE_SLEEP=0 \
        sh "$FETCH" >"$work/log" 2>&1
    status=$?
    MAX_CYCLES=1
    ATTEMPT_SLEEPS=0
    return "$status"
}

reset_case() {
    rm -f "$data/prices.bean" "$data/.prices.bean."* "$stub_dir/failed"
    printf '%s\n' "$1" >"$stub_dir/mode"
}

# --- a failed fetch must not touch the file it cannot replace ---------------
reset_case fail
printf 'old\n' >"$data/prices.bean"
chmod 600 "$data/prices.bean"
run
check "a failed fetch exits cleanly" "$([ "$status" -eq 0 ] && echo 1 || echo 0)" "$status"
check "a failed fetch keeps prices.bean" \
    "$([ "$(cat "$data/prices.bean")" = old ] && echo 1 || echo 0)" \
    "$(head -1 "$data/prices.bean")"
check "a failed fetch preserves the mode" \
    "$([ "$(stat -c %a "$data/prices.bean")" = 600 ] && echo 1 || echo 0)" \
    "$(stat -c %a "$data/prices.bean")"
check "a failed fetch leaves no temp file" \
    "$([ -z "$(ls -A "$data" | grep -v '^prices\.bean$')" ] && echo 1 || echo 0)" \
    "$(ls -A "$data")"

# --- a fetch that "succeeds" with no price lines is a failure too ----------
reset_case empty
printf 'old\n' >"$data/prices.bean"
run
check "empty upstream output keeps prices.bean" \
    "$([ "$(cat "$data/prices.bean")" = old ] && echo 1 || echo 0)"

# --- nothing to fall back on: no file must be created ---------------------
reset_case fail
rm -f "$data/prices.bean"
run
check "a failed first run creates no prices.bean" \
    "$([ ! -e "$data/prices.bean" ] && echo 1 || echo 0)"

# --- a good fetch replaces the file ---------------------------------------
reset_case ok
printf 'old\n' >"$data/prices.bean"
chmod 600 "$data/prices.bean"
run
lines=$(wc -l <"$data/prices.bean")
check "a good fetch replaces prices.bean" "$([ "$lines" -eq 8 ] && echo 1 || echo 0)" "$lines"
check "a good fetch writes every symbol" \
    "$([ "$(grep -Ec 'price (MSCIG|VSC|VEU|EMIM)' "$data/prices.bean")" -eq 8 ] && echo 1 || echo 0)" \
    "$(grep -Ec 'price (MSCIG|VSC|VEU|EMIM)' "$data/prices.bean")"
# A previous 0600 file keeps its bits plus the other-read bit the dashboard needs
# (uid 10001 across the bind mount), so this asserts that bit, not a literal 644.
# `case` rather than arithmetic: a shell reads a leading 0 as octal.
mode=$(stat -c %a "$data/prices.bean")
case "$mode" in
    *[4567]) ledger_readable=1 ;;
    *) ledger_readable=0 ;;
esac
check "a good fetch makes prices.bean readable for the dashboard" \
    "$ledger_readable" "$mode"
check "a good fetch leaves no temp file" \
    "$([ -z "$(ls -A "$data" | grep -v '^prices\.bean$')" ] && echo 1 || echo 0)" \
    "$(ls -A "$data")"

# --- one 429 inside a cycle is retried -----------------------------------
reset_case once
printf 'old\n' >"$data/prices.bean"
ATTEMPT_SLEEPS="0 0"
run
lines=$(wc -l <"$data/prices.bean")
check "a 429 is retried within the cycle" "$([ "$lines" -eq 8 ] && echo 1 || echo 0)" "$lines"

# --- and a cycle that fails completely is retried in the next one --------
reset_case once
printf 'old\n' >"$data/prices.bean"
MAX_CYCLES=2
run
lines=$(wc -l <"$data/prices.bean")
check "a failed cycle is retried later" "$([ "$lines" -eq 8 ] && echo 1 || echo 0)" "$lines"

# --- the container case: several cycles, never crash on a 429 -----------
reset_case fail
printf 'old\n' >"$data/prices.bean"
MAX_CYCLES=3
run
check "repeated failures still exit 0" "$([ "$status" -eq 0 ] && echo 1 || echo 0)" "$status"
check "repeated failures keep prices.bean" \
    "$([ "$(cat "$data/prices.bean")" = old ] && echo 1 || echo 0)"
check "failures are logged" \
    "$(grep -q 'keeping the previous prices' "$work/log" && echo 1 || echo 0)" \
    "$(tail -2 "$work/log")"

if [ "$failures" -eq 0 ]; then
    echo
    echo "ALL CHECKS PASSED"
    exit 0
fi
echo
echo "$failures CHECK(S) FAILED"
exit 1
