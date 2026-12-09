#!/bin/bash
# ============================================================
# markets — Portfolio & Markets dashboard
# ============================================================
# Stdlib-only Python service (no pip, no shell) that serves the static UI plus
# /api/dashboard and /api/healthz behind Traefik. It is a browser-only surface,
# so it keeps the shared basic `auth` — pointing a script at it is the whole
# point of the 401 assertions below.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "markets"
log_header "Markets (Portfolio & Global Indicators)"

# Router host: $MARKETS_DOMAIN from _helpers.sh, which mirrors the nested
# default in docker-compose.services.yml (markets.<STREAMING_DOMAIN> unless
# MARKETS_DOMAIN is set). The subname is labels-only: AdGuard rewrites
# *.<STREAMING_DOMAIN> to this host, so no DNS record, no certificate file and
# no published port are involved.
MARKETS_URL="https://${MARKETS_DOMAIN}"

log_info "--- Container ---"
check_container_running "markets"
check_container_healthy "markets"
check_container_user "markets" "10001:10001"
check_no_published_ports "markets"
check_routed_through_traefik "markets"

log_info ""
log_info "--- Access Control & Security ---"
check_http_unauthorized "$MARKETS_URL" "401"
check_http_unauthorized "$MARKETS_URL/api/healthz" "401"
check_router "$MARKETS_DOMAIN" "401"
check_header "$MARKETS_URL" "strict-transport-security" "max-age=31536000"

log_info "Checking container hardening flags..."
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Hardening flags — Docker checks disabled"
else
    inspect_markets() { docker_cmd inspect -f "$1" "markets" 2>/dev/null; }

    if [ "$(inspect_markets '{{.HostConfig.ReadonlyRootfs}}')" = "true" ]; then
        log_pass "Root filesystem is read-only"
    else
        log_fail "Root filesystem is writable (expected read_only: true)"
    fi

    if inspect_markets '{{json .HostConfig.CapDrop}}' | grep -q 'ALL'; then
        log_pass "All capabilities dropped (cap_drop: ALL)"
    else
        log_fail "cap_drop does not contain ALL"
    fi

    if inspect_markets '{{json .HostConfig.SecurityOpt}}' | grep -q 'no-new-privileges'; then
        log_pass "no-new-privileges is set"
    else
        log_fail "no-new-privileges is missing"
    fi

    mem_limit="$(inspect_markets '{{.HostConfig.Memory}}')"
    if [ "$mem_limit" = "201326592" ]; then
        log_pass "Memory limit is 192M"
    else
        log_fail "Memory limit is '${mem_limit:-unknown}' (expected 192M = 201326592)"
    fi

    # The cache is the only writable path: it must be the tmpfs, not the image.
    if inspect_markets '{{json .HostConfig.Tmpfs}}' | grep -q '/tmp/markets-cache'; then
        log_pass "Cache directory is mounted as tmpfs (the only writable path)"
    else
        log_fail "No tmpfs at /tmp/markets-cache — a read-only rootfs would break caching"
    fi
fi

log_info ""
log_info "--- Functional Checks (in-container, stdlib only) ---"
# python:3.11-slim ships neither curl nor wget (that is why docker_http_get
# cannot be used here), so the probes run through python's urllib.
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "API probes — container checks disabled (remote mode)"
else
    probe_health="$(docker_exec "markets" python -c "
import json
import time
import urllib.request

# The first samples are written by the startup quote poll, which runs in the
# background, so give the recording a moment to appear instead of racing it.
deadline = time.time() + 20
while True:
    data = json.load(urllib.request.urlopen('http://127.0.0.1:8080/api/healthz', timeout=8))
    if data['history']['instruments'] or time.time() > deadline:
        break
    time.sleep(1)
assert data['service'] == 'markets', data.get('service')
assert data['status'] in ('ok', 'degraded'), data.get('status')
assert data['instruments'] > 0, data.get('instruments')
assert set(data['ranges']) == {'1m', '1w', '3m', '6m', '1y', '5y', 'max'}, sorted(data['ranges'])
assert data['cache']['writable'] is True, data.get('cache')
# The rate-limit gate: one per endpoint, so a throttled chart endpoint does not
# freeze the quotes (and the flag explains why requests stop reaching Onvista).
# 'anchors' is the performance_values backfill, gated separately because it is
# the one history endpoint that still answers; 'daily' is the market data
# upstream the dense series backfill reads (a different host, its own bucket).
assert set(data['upstream']['scopes']) == {
    'quotes',
    'series',
    'anchors',
    'daily',
}, data.get('upstream')
assert isinstance(data['upstream']['rate_limited'], bool), data.get('upstream')
# A scope's status is the last HTTP code it saw: 429 while Onvista keeps its
# chart endpoint closed, None once it answers again -- so this must not pin 429.
scope = data['upstream']['scopes']['series']
assert scope['status'] in (None, 403, 429, 500, 502, 503, 504), scope
assert isinstance(scope['consecutive_blocks'], int), scope
# Once the streak says the endpoint is closed (not busy) the pause switches to
# days; `closed` is what the banner keys on, so the two must agree.
assert isinstance(scope['closed'], bool), scope
assert isinstance(data['upstream']['closed'], bool), data.get('upstream')
assert scope['closed'] is True or scope['closed_cooldown_seconds'] == 0, scope
# retry_in_seconds is rounded to 0.1 s, so a gate in its last 50 ms reports
# rate_limited=True with 0.0: assert the direction that carries meaning, not
# an exact round-trip.
assert scope['retry_in_seconds'] >= 0, scope
assert scope['rate_limited'] is True or scope['retry_in_seconds'] == 0, scope
# The chart history recorded by the service itself is the only line source left
# while that endpoint answers 429, so a deployment without a writable state
# directory has no charts at all -- that is a failure, not a warning.
assert data['history']['enabled'] is True, data.get('history')
assert data['history']['writable'] is True, data.get('history')
assert data['history']['instruments'] > 0, data.get('history')
assert data['history']['samples'] > 0, data.get('history')
# The backfill from performance_values (the history endpoint that still answers):
# it gives every range a shape before enough samples exist.
assert data['history']['anchors_enabled'] is True, data.get('history')
assert isinstance(data['history']['anchor_instruments'], int), data.get('history')
assert data['history']['anchors_fetched_at'] is None or isinstance(
    data['history']['anchors_fetched_at'], str
), data.get('history')
# The fund NAV series price-fetcher writes into bean_folder/prices.bean: the only
# dense daily history the four portfolio funds have while Onvista keeps its chart
# endpoint closed, so an unreadable/missing file is a failure worth reporting.
ledger = data['history']['ledger']
assert isinstance(ledger, dict), data.get('history')
assert ledger['available'] is True, ledger
assert set(ledger['symbols']) == {'EMIM', 'MSCIG', 'VEU', 'VSC'}, ledger
assert isinstance(ledger['points'], int) and ledger['points'] > 0, ledger
# The daily series backfilled from the market data upstream: the only *dense*
# history the six markets instruments have, because Onvista's chart endpoint is
# closed to anonymous callers and its anchors carry ~14 dates a year.  One
# stored document per instrument and no error is the healthy shape; a failure
# here is what made the markets tab a straight stub (2026-12-08).
daily = data['history']['daily']
assert isinstance(daily, dict), data.get('history')
assert daily['enabled'] is True, daily
assert daily['writable'] is True, daily
assert daily['expected'] == 6, daily
assert daily['instruments'] == daily['expected'], daily
assert isinstance(daily['points'], int) and daily['points'] >= 6 * 60, daily
assert daily['error'] is None, daily
assert set(daily['sources']) == {
    'sp500',
    'nasdaq',
    'brent',
    'gold_eur',
    'usdeur',
    'btc_eur',
}, daily.get('sources')
# A 403 closes a host-wide gate (the client is refused, not one endpoint), and
# cache_max_age carries the TTL floor the upstream's Cache-Control asked for.
assert data['upstream']['host']['status'] in (None, 403), data.get('upstream')
assert isinstance(data['upstream']['cache_max_age'], dict), data.get('upstream')
print(data['status'], data['instruments'], data['cache']['directory'], data['history']['samples'])
" 2>/dev/null)"
    case "$probe_health" in
        "ok "*|"degraded "*)
            log_pass "/api/healthz OK: $probe_health" ;;
        *)
            log_fail "/api/healthz probe failed (got '${probe_health:-no output}')" ;;
    esac

    # The dashboard payload must say *how many* 429s in a row back a pause: one
    # is a busy endpoint, several mean the endpoint is closed to this client
    # (Onvista shut its history API to anonymous callers on 2026-12-04) and the
    # banner has to word it that way instead of promising a next attempt.
    probe_dashboard="$(docker_exec "markets" python -c "
import json
import urllib.request

data = json.load(urllib.request.urlopen('http://127.0.0.1:8080/api/dashboard?range=1m', timeout=8))
blocks = data.get('rate_limited_blocks')
assert isinstance(blocks, int), blocks
assert blocks == 0 or data.get('rate_limited') is True, (blocks, data.get('rate_limited'))
# rate_limited_closed is the gate's own verdict: the pause it is honouring is the
# long "endpoint is closed" window, not a transient cooldown.
closed = data.get('rate_limited_closed')
assert isinstance(closed, bool), closed
assert closed is False or data.get('upstream_retry_in_seconds', 0) > 3600, (
    closed,
    data.get('upstream_retry_in_seconds'),
)
# Every chart names its source: Onvista's series, or the parts the line is built
# from -- the samples recorded here, the fund NAV history in the ledger next door,
# the daily series backfilled from the market data upstream and the dated anchors
# backfilled from performance_values -- or nothing yet.  A named part must be
# backed by the history block saying so.
history = data['history']
assert history['enabled'] is True, history
assert isinstance(history['used'], bool), history
assert isinstance(history['anchors_used'], bool), history
assert isinstance(history['ledger_used'], bool), history
assert isinstance(history['daily_used'], bool), history
ALLOWED_PARTS = {'upstream', 'none', 'local', 'ledger', 'daily', 'anchors'}
sources = {item.get('points_source') for item in data['instruments'].values()}
for source in sources:
    assert isinstance(source, str) and source, sources
    parts = source.split('+')
    assert set(parts) <= ALLOWED_PARTS, sources
    assert len(parts) == len(set(parts)), sources
    # 'upstream' and 'none' are whole answers, never a part of a joined name.
    assert len(parts) == 1 or not ({'upstream', 'none'} & set(parts)), sources


def names(source, part):
    return part in source.split('+')


assert not any(names(source, 'local') for source in sources) or history[
    'used'
] is True, (sources, history)
assert not any(names(source, 'anchors') for source in sources) or history[
    'anchor_instruments'
] > 0, (sources, history)
assert not any(names(source, 'ledger') for source in sources) or history[
    'ledger_used'
] is True, (sources, history)
# The point of the daily backfill: the markets tab must actually draw a line from
# it, in every range -- that is the 2026-12-08 report this test exists to stop
# from coming back.
assert not any(names(source, 'daily') for source in sources) or history['daily'][
    'instruments'
] > 0, (sources, history['daily'])
markets_tab = next(tab for tab in data['tabs'] if tab['id'] == 'markets')
for item_id in markets_tab['instruments']:
    item = data['instruments'][item_id]
    assert names(item['points_source'], 'daily'), (item_id, item['points_source'])
    assert len(item['points']) >= 5, (item_id, len(item['points']))
print('blocks', blocks, 'sources', ','.join(sorted(sources)))
" 2>/dev/null)"
    case "$probe_dashboard" in
        "blocks "*"sources "*)
            log_pass "/api/dashboard reports the 429 streak and chart sources ($probe_dashboard)" ;;
        *)
            log_fail "/api/dashboard streak probe failed (got '${probe_dashboard:-no output}')" ;;
    esac

    # A bad range must be a 400 listing the valid windows — never a silent
    # fallback to DEFAULT_RANGE (that would show the wrong chart with no hint).
    probe_range="$(docker_exec "markets" python -c "
import json
import urllib.error
import urllib.request

try:
    urllib.request.urlopen('http://127.0.0.1:8080/api/dashboard?range=99y', timeout=8)
except urllib.error.HTTPError as exc:
    body = json.loads(exc.read().decode())
    assert exc.code == 400, exc.code
    assert 'max' in body['available'], body
else:
    raise SystemExit('unknown range was accepted')
print('unknown range -> 400')
" 2>/dev/null)"
    if [ "$probe_range" = "unknown range -> 400" ]; then
        log_pass "Unknown range is rejected with 400 + the available windows"
    else
        log_fail "Unknown range handling broken (got '${probe_range:-no output}')"
    fi

    probe_static="$(docker_exec "markets" python -c "
import urllib.request

html = urllib.request.urlopen('http://127.0.0.1:8080/', timeout=8).read().decode()
for needle in ('Portfolio &amp; Markets', '/styles.css', '/vendor/chart.umd.min.js', '/app.js'):
    assert needle in html, needle
bundle = urllib.request.urlopen('http://127.0.0.1:8080/vendor/chart.umd.min.js', timeout=8).read(64)
assert bundle, 'chart bundle is empty'
print('static UI served')
" 2>/dev/null)"
    if [ "$probe_static" = "static UI served" ]; then
        log_pass "index.html and the Chart.js bundle are served"
    else
        log_fail "Static UI probe failed (got '${probe_static:-no output}')"
    fi

    check_process_in_container "markets" "python"
fi

log_info ""
log_info "--- Image Contents (repo) ---"
check_file_exists "$REPO_ROOT/markets/Dockerfile"
check_file_exists "$REPO_ROOT/markets/.dockerignore"
check_file_exists "$REPO_ROOT/markets/server.py"
check_file_exists "$REPO_ROOT/markets/instruments.json"
check_file_exists "$REPO_ROOT/markets/static/index.html"
check_file_exists "$REPO_ROOT/markets/static/vendor/chart.umd.min.js"

check_tls_cert "$MARKETS_DOMAIN" 443

log_info ""
log_info "NOTE: the 403 (WAN-sourced) case cannot be produced from the LAN —"
log_info "access ${MARKETS_URL} from mobile data without the VPN to see it."

print_summary

