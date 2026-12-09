#!/bin/sh
# Fetch the daily NAV series of the MyInvestor funds into bean_folder/prices.bean.
#
# This lives in a script instead of the compose `command:` on purpose.  The old
# one-liner truncated the target *before* asking Yahoo (`pricehist ... >
# /app/data/prices.bean`), so a single upstream failure left an empty file, and
# with `set -e` took the container into a restart loop that emptied it again.
# prices.bean is gitignored (`.gitignore: */prices.bean`), so an emptied file is
# not recoverable from git and Fava silently loses the valuation of every fund.
#
# Yahoo answers this host with `HTTP 429 Too Many Requests` in bursts -- verified
# 2026-12-06: the same request returns 200 through another egress while this
# host's public IP gets 429 on `query1`/`query2` for every path and every
# User-Agent, and `finance.yahoo.com` itself stays 200.  A throttle like that is
# transient, so the fix is to keep the last good file and try again:
#
#   * every cycle fetches into a temporary file in the same directory and only
#     renames it over prices.bean once *all* symbols came back with price lines
#     (a rename is atomic, so Fava never reads a half-written ledger);
#   * a cycle is retried a few times with a growing pause, and a cycle that still
#     fails keeps the previous prices.bean and comes back in 30 minutes instead
#     of a whole day;
#   * an empty (or line-less) result is a failure too, because pricehist can exit
#     0 after an upstream error page.
#
# Nothing here exits on a failed fetch: the container must stay up, otherwise
# `restart: unless-stopped` would reinstall pricehist and hammer Yahoo again.
# Only a failed `pip install` ends the script, and that is deliberate -- Docker
# then restarts the container with the image's own backoff.
#
# The env knobs exist for price-fetcher/tests/test_fetch_prices.sh; the defaults
# are what the container runs with.
set -eu

DATA_DIR="${PRICES_DIR:-/app/data}"
PRICES_FILE="${PRICES_FILE:-$DATA_DIR/prices.bean}"
START_DATE="${PRICES_START_DATE:-2026-03-01}"
PRICEHIST="${PRICEHIST_BIN:-$HOME/.local/bin/pricehist}"
CYCLE_SLEEP="${PRICES_CYCLE_SLEEP:-86400}"
RETRY_SLEEP="${PRICES_RETRY_SLEEP:-1800}"
# Pause before the 1st/2nd/3rd attempt inside one cycle (seconds).
ATTEMPT_SLEEPS="${PRICES_ATTEMPT_SLEEPS:-0 120 600}"
# 0 = loop forever (the container); a number = stop after that many cycles.
MAX_CYCLES="${PRICES_MAX_CYCLES:-0}"

# "<yahoo symbol>:<beancount commodity>" -- the pair MUST exist in
# bean_folder/accounts.bean as `commodity <NAME>`.
#
# EMIM (iShares Emerging Markets Index Fund (IE) S EUR ACC, ISIN
# IE000QAZP7L2) is the same fund as `em` in markets/instruments.json (Onvista
# FUND 302303459).  Its Yahoo symbol is not guessable from the others: it came
# from `v1/finance/search?q=IE000QAZP7L2`, and without it the ledger carried the
# EMIM lots at their EUR cost because prices.bean had no series for the fund.
SYMBOLS="0P0001XF40.F:MSCIG 0P0000XR9M.F:VSC 0P00000RN9.F:VEU 0P0001XF3Z.F:EMIM"

log() {
    echo "price-fetcher: $*"
}

ensure_pricehist() {
    if [ -x "$PRICEHIST" ]; then
        return 0
    fi
    log "installing pricehist into $HOME"
    mkdir -p "$HOME"
    pip install --no-cache-dir --user pricehist
}

# fetch_all TARGET -- append every symbol to TARGET; non-zero if any fetch failed
# or produced nothing usable.
fetch_all() {
    target="$1"
    : >"$target"
    for pair in $SYMBOLS; do
        symbol="${pair%%:*}"
        base="${pair##*:}"
        log "fetching $base ($symbol) since $START_DATE"
        if ! "$PRICEHIST" fetch yahoo "$symbol" -s "$START_DATE" -o beancount \
            --fmt-base "$base" >>"$target"; then
            log "fetching $base failed"
            return 1
        fi
    done
    if [ ! -s "$target" ]; then
        log "upstream returned no prices"
        return 1
    fi
    # pricehist writes `YYYY-MM-DD price COMMODITY <value> EUR`; a 429 error page
    # saved as output has no such line, so this is the cheap sanity check.
    if ! grep -q '^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] price ' "$target"; then
        log "upstream returned no price lines"
        return 1
    fi
    return 0
}

# publish TMP -- rename TMP over prices.bean, keeping the current file mode but
# making sure the markets dashboard can read it.
#
# That second part is not cosmetic.  Two consumers read this file: fava as uid
# 1000 (the owner, same as this script) and the markets dashboard, which runs as
# uid 10001 and reads it across a read-only bind mount.  `mktemp` creates 0600,
# and preserving the previous mode kept an owner-only file owner-only for good --
# 2026-12-08 the file was 0600, so `history.ledger.available` was false, every
# fund fell back to Onvista's sparse anchors and nothing in the dashboard said
# why.  Keep the mode otherwise (an operator may have reasons), but always give
# the other-read bit back.
publish() {
    tmp="$1"
    mode=0644
    if [ -e "$PRICES_FILE" ]; then
        mode=$(stat -c %a "$PRICES_FILE" 2>/dev/null || echo 0644)
    fi
    chmod "$mode" "$tmp"
    chmod o+r "$tmp"
    mv -f -- "$tmp" "$PRICES_FILE"
    log "wrote $(wc -l <"$PRICES_FILE") price lines to $PRICES_FILE"
}

# attempt -- one fetch into a temp file; publishes it only on complete success.
attempt() {
    # Same directory as the target, so the rename below is atomic (no copy
    # across filesystems) and a half-written temp file is never visible as
    # prices.bean.
    tmp=$(mktemp "$DATA_DIR/.prices.bean.XXXXXX")
    if fetch_all "$tmp"; then
        publish "$tmp"
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

ensure_pricehist

cycle=0
while :; do
    cycle=$((cycle + 1))
    log "cycle $cycle: fetching prices from Yahoo Finance"
    ok=0
    for delay in $ATTEMPT_SLEEPS; do
        if [ "$delay" -gt 0 ]; then
            sleep "$delay"
        fi
        if attempt; then
            ok=1
            break
        fi
        log "cycle $cycle: keeping the previous prices (upstream did not cooperate)"
    done

    if [ "$ok" = 1 ]; then
        next="$CYCLE_SLEEP"
        log "cycle $cycle finished; sleeping ${next}s"
    else
        next="$RETRY_SLEEP"
        log "cycle $cycle gave up; retrying in ${next}s"
    fi

    if [ "$MAX_CYCLES" -gt 0 ] && [ "$cycle" -ge "$MAX_CYCLES" ]; then
        log "stopping after $cycle cycle(s) because PRICES_MAX_CYCLES=$MAX_CYCLES"
        exit 0
    fi
    sleep "$next"
done
