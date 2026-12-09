#!/usr/bin/env python3
"""Offline behavioural checks for markets/server.py (no upstream calls).

Run from anywhere:  python3 markets/tests/test_server.py

Everything is stdlib: the parsers, the cache and the HTTP handler are exercised
against fake fetch functions, so this needs neither Docker nor network access.
It is excluded from the image build (markets/.dockerignore) and is not wired
into start-homelab.sh; tests/status/test_markets.sh covers the deployed
container instead.
"""
import email.message
import email.utils
import json
import os
import socket
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import server  # noqa: E402

failures = []


def check(name, condition, detail=""):
    if condition:
        print(f"PASS {name}")
    else:
        failures.append(name)
        print(f"FAIL {name} {detail}")


config = server.load_config(server.CONFIG_PATH)
check("config instruments", len(config.instruments) == 10, str(len(config.instruments)))
check("config tabs", [t.id for t in config.tabs] == ["portfolio", "markets"])
check(
    "every instrument reachable",
    set(config.instruments)
    == {item for tab in config.tabs for item in tab.instruments},
)

BASE_MS = 1794500000000
check("parse_time ms", server.parse_time(1794500479000) == 1794500479000)
check("parse_time s", server.parse_time(1794500479) == 1794500479000)
iso_expected = int(datetime(2026, 11, 21, 22, tzinfo=timezone.utc).timestamp() * 1000)
check("parse_time iso", server.parse_time("2026-11-21T22:00:00.000Z") == iso_expected)
check("parse_time too small", server.parse_time(3000) is None)
check("parse_time none", server.parse_time(None) is None)

points, meta = server.parse_series(
    {
        "datetimeTick": [
            BASE_MS + 3000,
            BASE_MS + 1000,
            BASE_MS + 2000,
            BASE_MS + 2000,
            None,
        ],
        "tick": [3, 1, "2.5", 2.7, 9],
        "isoCurrency": "EUR",
    }
)
check(
    "parse_series sorted+deduped",
    points
    == [[BASE_MS + 1000, 1.0], [BASE_MS + 2000, 2.7], [BASE_MS + 3000, 3.0]],
    points,
)
check("parse_series meta", meta.get("currency") == "EUR", meta)

merged = server.merge_quote(points, {"last": 4.0, "ts": BASE_MS + 4000})
check("merge_quote appends newest", merged[-1] == [BASE_MS + 4000, 4.0], merged)
merged = server.merge_quote(points, {"last": 9.0, "ts": BASE_MS + 3000})
check("merge_quote overwrites equal ts", merged[-1] == [BASE_MS + 3000, 9.0], merged)
merged = server.merge_quote(points, {"last": 9.0, "ts": BASE_MS + 500})
check("merge_quote ignores older", merged[-1] == [BASE_MS + 3000, 3.0], merged)

stats = server.window_stats(
    [[BASE_MS, 10.0], [BASE_MS + 1000, 12.0], [BASE_MS + 2000, 9.0]]
)
check("window_stats", stats["first"] == 10.0 and stats["last"] == 9.0, stats)

down = server.downsample([[i, float(i)] for i in range(1000)], 100)
check("downsample length", len(down) == 100, len(down))
check("downsample endpoints", down[0][0] == 0 and down[-1][0] == 999)

quote = server.quote_from_payload(
    {
        "last": 25.5,
        "previousLast": 25.0,
        "datetimeLast": 1794500479000,
        "isoCurrency": "EUR",
        "displayUnit": "EUR",
    },
    config.instruments["world"],
)
check("quote_from_payload", quote["last"] == 25.5 and quote["change"] == 0.5, quote)
check("quote_from_payload stale", quote["stale"] is False)

QUOTE = {
    "last": 100.0,
    "previousLast": 99.0,
    "datetimeLast": 1794500479000,
    "isoCurrency": "EUR",
    "displayUnit": "EUR",
}
HISTORY = {
    "datetimeTick": [1794400000000, 1794450000000, 1794500000000],
    "tick": [98.0, 99.5, 100.5],
    "isoCurrency": "EUR",
}


def fake_fetch_quote(instrument):
    return server.quote_from_payload(QUOTE, instrument)


def fake_fetch_history(instrument, upstream_range):
    parsed, meta = server.parse_series(HISTORY)
    return {
        "id": instrument.id,
        "points": parsed,
        "currency": meta.get("currency") or instrument.currency,
        "unit": meta.get("unit") or instrument.unit_label,
        "fetched_at": server.now_ms(),
        "stale": False,
    }


def fake_fetch_anchors(instrument):
    """Dated anchors around today, so every range sees at least one.

    performance_values is the endpoint that still answers while
    simple_chart_history is closed; it returns one price per fixed offset.
    """

    now = server.now_ms()
    return {
        "id": instrument.id,
        "points": [
            [now - 200 * 86400000, 90.0],
            [now - 30 * 86400000, 95.0],
            [now - 3 * 86400000, 98.0],
        ],
        "fetched_at": now,
    }


def fake_fetch_daily_symbol(symbol):
    """Sixty daily closes for any ticker, so no test ever reaches Yahoo.

    The projection makes a fund-vs-markets difference visible: identical ticks
    would hide a card drawn from the wrong source.
    """

    now = server.now_ms()
    base = 1.08 if symbol == "EURUSD=X" else 1000.0
    return {
        "symbol": symbol,
        "points": [
            [now - (60 - day) * 86400000, base + day] for day in range(60)
        ],
        "currency": "EUR" if symbol in {"BTC-EUR"} else "USD",
        "fetched_at": now,
    }


server.fetch_quote = fake_fetch_quote
server.fetch_history = fake_fetch_history
server.fetch_anchors = fake_fetch_anchors
# The real fetch stays reachable: one test below drives it through a fake
# fetch_json to pin the URL, the gate scope and the User-Agent it sends.
REAL_FETCH_DAILY_SYMBOL = server.fetch_daily_symbol
server.fetch_daily_symbol = fake_fetch_daily_symbol


with tempfile.TemporaryDirectory() as tmp:
    data = server.MarketData(config, server.DiskCache(Path(tmp)))
    payload, status = data.dashboard("1m")
    check("dashboard status", status == 200, status)
    check("dashboard instruments", len(payload["instruments"]) == 10)
    check("dashboard tabs", len(payload["tabs"]) == 2)
    world = payload["instruments"]["world"]
    check("dashboard last", world["last"] == 100.0, world["last"])
    check("dashboard quote", world["quote"]["change_pct"] is not None, world["quote"])
    check("dashboard points", len(world["points"]) >= 3, len(world["points"]))
    check(
        "an open chart endpoint is served as upstream history",
        world["points_source"] == "upstream",
        world["points_source"],
    )
    check("dashboard not stale", world["stale"] is False and payload["stale"] is False)
    health = data.health()
    check("health ok", health["status"] == "ok" and health["ranges"]["1m"]["cached"])
    check("cache writable", Path(tmp, "quotes.json").is_file())

    httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), server.MarketsHandler)
    httpd.data = data
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{httpd.server_address[1]}"
    try:
        with urllib.request.urlopen(base + "/api/healthz") as response:
            body = json.loads(response.read())
            check(
                "GET /api/healthz",
                response.status == 200 and body["service"] == "markets",
            )
            check(
                "healthz headers",
                response.headers["Content-Security-Policy"].startswith("default-src"),
            )
        with urllib.request.urlopen(base + "/api/dashboard?range=1w") as response:
            body = json.loads(response.read())
            check(
                "GET /api/dashboard",
                response.status == 200 and body["range"]["key"] == "1w",
            )
        with urllib.request.urlopen(base + "/robots.txt") as response:
            check("GET /robots.txt", b"Disallow: /" in response.read())
        try:
            urllib.request.urlopen(base + "/api/dashboard?range=bogus")
            check("unknown range", False)
        except urllib.error.HTTPError as exc:
            check("unknown range", exc.code == 400, exc.code)
        request = urllib.request.Request(base + "/api/dashboard", data=b"", method="POST")
        try:
            urllib.request.urlopen(request)
            check("POST rejected", False)
        except urllib.error.HTTPError as exc:
            check(
                "POST rejected",
                exc.code == 405 and exc.headers["Allow"] == "GET, HEAD",
                exc.code,
            )
        try:
            urllib.request.urlopen(base + "/nope")
            check("404", False)
        except urllib.error.HTTPError as exc:
            check("404", exc.code == 404, exc.code)

        # Request desync: a body on a request we do not read must never be
        # parsed as the next request on the keep-alive socket. Before the
        # _drop_body() guard this answered 405 *and* served the smuggled GET.
        host, port = httpd.server_address[:2]
        # /robots.txt is the marker: its body ("User-agent: …") never appears in
        # the dashboard payload, so seeing it means the smuggled request ran.
        smuggled = b"GET /robots.txt HTTP/1.1\r\nHost: sm\r\n\r\n"
        for method in (b"POST", b"GET"):
            payload = (
                method
                + b" /api/dashboard HTTP/1.1\r\nHost: x\r\nContent-Length: "
                + str(len(smuggled)).encode()
                + b"\r\n\r\n"
                + smuggled
            )
            with socket.create_connection((host, port), timeout=8) as conn:
                conn.sendall(payload)
                conn.shutdown(socket.SHUT_WR)
                raw = b""
                while True:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    raw += chunk
            reply = raw.decode("utf-8", "replace")
            label = method.decode()
            check(
                f"{label} with a body: exactly one response",
                reply.count("HTTP/1.1 ") == 1,
                reply.count("HTTP/1.1 "),
            )
            check(
                f"{label} with a body: smuggled request not served",
                "User-agent:" not in reply,
            )
            check(
                f"{label} with a body: Connection: close advertised",
                "connection: close" in reply.lower(),
            )
    finally:
        httpd.shutdown()
        httpd.server_close()
        data.close()

# ---------------------------------------------------------------------------
# Rate-limit handling
# ---------------------------------------------------------------------------
# Onvista answers HTTP 429 per client IP.  Ten instruments per range, retried
# 0.6 s later and again on every 5 min dashboard poll, is what keeps the block
# alive -- so a 429 now closes a per-endpoint gate instead of being retried.

server._UPSTREAM_GATES.reset()
gate = server.RateLimitGate(60.0, 240.0)
gate.check()
check("gate open", gate.remaining() == 0 and gate.state()["rate_limited"] is False)
applied = gate.block()
check("gate block applies cooldown", applied == 60.0, applied)
check("gate remaining", 55.0 <= gate.remaining() <= 60.0, gate.remaining())
try:
    gate.check()
    check("gate check raises while cooling down", False)
except server.UpstreamError as exc:
    check(
        "gate check raises while cooling down",
        exc.status == 429 and "429" in str(exc) and "60s" in str(exc),
        (exc.status, str(exc)),
    )
check("gate re-block does not escalate", gate.block() == 0.0)
gate._until = 0.0  # pretend the window expired
check("gate escalates on the next 429", gate.block() == 120.0)
gate._until = 0.0
check("gate escalation is capped", gate.block() == 240.0)
gate.note_success()
gate._until = 0.0
check("gate resets after a success", gate.block() == 60.0)

# A 429 that comes back after every cooldown is not a busy endpoint but one
# that is closed to this client (Onvista's history API answered every anonymous
# caller with 429 from 2026-12-04 on), so the count travels to the UI: one block
# is "rate-limiting", several are "closed rather than busy".
streak_gates = server.UpstreamGates(("quotes", "series"), 60.0, 240.0)
check("an open gate reports no blocks", streak_gates.pause_blocks() == 0)
streak_gates.block("series")
check(
    "one block is reported as one",
    streak_gates.pause_blocks() == 1,
    streak_gates.pause_blocks(),
)
for expected in (2, 3):
    streak_gates.gate("series")._until = 0.0  # pretend the window expired
    streak_gates.block("series")
    check(
        f"{expected} blocks in a row are counted",
        streak_gates.pause_blocks() == expected,
        streak_gates.pause_blocks(),
    )
streak_gates.note_success("series")
check(
    "a success clears the block count",
    streak_gates.pause_blocks() == 0,
    streak_gates.pause_blocks(),
)
streak_gates.block_host()
check(
    "a host-wide 403 counts as one block",
    streak_gates.pause_blocks() == 1,
    streak_gates.pause_blocks(),
)

floor_gate = server.RateLimitGate(60.0, 3600.0)
check("Retry-After is a floor", floor_gate.block(300.0) == 300.0)

check(
    "Retry-After seconds parsed",
    server._retry_after_seconds({"Retry-After": "120"}) == 120.0,
)
_http_date = email.utils.formatdate(time.time() + 90, usegmt=True)
_parsed_date = server._retry_after_seconds({"Retry-After": _http_date})
check(
    "Retry-After HTTP date parsed",
    _parsed_date is not None and 80.0 <= _parsed_date <= 95.0,
    _parsed_date,
)
check("Retry-After absent", server._retry_after_seconds(None) is None)
check(
    "Retry-After garbage",
    server._retry_after_seconds({"Retry-After": "soon"}) is None,
)


# A rate-limited deployment must serve the cached series, say so once (not per
# instrument) and must not re-run the fan-out until the cooldown is over.
server._UPSTREAM_GATES.reset()
limited_calls = []


def limited_fetch_history(instrument, upstream_range):
    limited_calls.append(instrument.id)
    # Mirror fetch_json(): the 429 closes the series gate before it surfaces.
    server._UPSTREAM_GATES.block("series")
    remaining = server._UPSTREAM_GATES.remaining("series")
    raise server.UpstreamError(server.RateLimitGate.message(remaining), 429)


server.fetch_history = limited_fetch_history
try:
    with tempfile.TemporaryDirectory() as tmp:
        limited = server.MarketData(config, server.DiskCache(Path(tmp)))
        try:
            payload, status = limited.dashboard("3m")
            check("rate-limited dashboard still answers", status == 200, status)
            check(
                "rate-limited payload flag",
                payload["rate_limited"] is True
                and payload["upstream_retry_in_seconds"] > 800,
                (payload["rate_limited"], payload["upstream_retry_in_seconds"]),
            )
            check(
                "a throttled endpoint is reported as a 429",
                payload["rate_limited_status"] == 429,
                payload["rate_limited_status"],
            )
            check(
                "a single 429 is not reported as a closed endpoint",
                payload["rate_limited_blocks"] == 1,
                payload["rate_limited_blocks"],
            )
            check(
                "rate-limited errors are series errors",
                payload["degraded"] is True
                and {error["scope"] for error in payload["errors"]} == {"series"}
                and len(payload["errors"]) == len(config.instruments),
                (payload["degraded"], len(payload["errors"])),
            )
            check(
                "rate-limited cards stay priced",
                payload["counts"]["available"] == len(config.instruments),
                payload["counts"],
            )
            health = limited.health()
            check(
                "healthz reports the cooldown",
                health["upstream"]["rate_limited"] is True
                and health["upstream"]["retry_in_seconds"] > 800,
                health["upstream"],
            )
            check(
                "only the throttled scope is paused",
                health["upstream"]["scopes"]["series"]["rate_limited"] is True
                and health["upstream"]["scopes"]["quotes"]["rate_limited"] is False,
                health["upstream"]["scopes"],
            )
            check(
                "first load hit the upstream once per instrument",
                len(limited_calls) == len(config.instruments),
                len(limited_calls),
            )
            limited.dashboard("3m")
            check(
                "cooldown load does not hammer the upstream",
                len(limited_calls) == len(config.instruments),
                len(limited_calls),
            )
        finally:
            limited.close()
finally:
    server.fetch_history = fake_fetch_history
    server._UPSTREAM_GATES.reset()


class FakeUpstream:
    """Minimal urlopen stand-in that always answers HTTP 429."""

    def __init__(self):
        self.calls = 0

    def __call__(self, request, timeout=None):
        self.calls += 1
        headers = email.message.Message()
        headers["Retry-After"] = "120"
        raise urllib.error.HTTPError(
            getattr(request, "full_url", "https://example.invalid"),
            429,
            "Too Many Requests",
            headers,
            None,
        )


original_urlopen = server.urllib.request.urlopen
fake_upstream = FakeUpstream()
try:
    server._UPSTREAM_GATES.reset()
    server.urllib.request.urlopen = fake_upstream
    try:
        server.fetch_json("https://example.invalid/history", "series")
        check("fetch_json raises on 429", False)
    except server.UpstreamError as exc:
        check(
            "fetch_json raises on 429",
            exc.status == 429 and "429" in str(exc),
            (exc.status, str(exc)),
        )
    check(
        "fetch_json 429 opens the gate",
        server._UPSTREAM_GATES.remaining("series") > 60,
    )
    check(
        "fetch_json 429 leaves the other scope alone",
        server._UPSTREAM_GATES.remaining("quotes") == 0,
    )
    check(
        "fetch_json 429 is not retried", fake_upstream.calls == 1, fake_upstream.calls
    )
    try:
        server.fetch_json("https://example.invalid/history", "series")
        check("fetch_json fails fast while cooling down", False)
    except server.UpstreamError as exc:
        check(
            "fetch_json fails fast while cooling down",
            exc.status == 429 and fake_upstream.calls == 1,
            (exc.status, fake_upstream.calls),
        )
finally:
    server.urllib.request.urlopen = original_urlopen

server._UPSTREAM_GATES.reset()
server._UPSTREAM_GATES.block("series", 600.0)
delay_429 = server._retry_delay(
    [{"id": "world", "message": "HTTP 429", "status": 429}],
    partial=False,
    scope="series",
)
check("429 snapshot retry follows the cooldown", delay_429 > 800.0, delay_429)
check(
    "other failures keep the short retry",
    server._retry_delay(
        [{"id": "world", "message": "HTTP 500", "status": 500}],
        partial=False,
        scope="series",
    )
    == float(server.CACHE_RETRY_AFTER_FAILURE),
)
check(
    "partial failures keep the partial retry",
    server._retry_delay(
        [{"id": "world", "message": "timeout"}], partial=True, scope="series"
    )
    == float(server.CACHE_RETRY_AFTER_PARTIAL),
)


# A cooldown expiry must cost one probe, not one fan-out.  While worker #1 is
# inside the rate limiter the others have already passed the first gate check,
# so fetch_json re-checks after wait(); without that, all ten workers hit an
# endpoint that is known to be throttled.  This forces the interleaving instead
# of racing threads: the limiter closes the gate between the two checks.
server._UPSTREAM_GATES.reset()
interleave_upstream = FakeUpstream()
original_limiter = server._RATE_LIMITER


class ClosingLimiter(server.RateLimiter):
    """Closes the series gate from inside wait(), between the two checks."""

    def wait(self, factor: float = 1.0) -> None:
        server._UPSTREAM_GATES.block("series", 600.0)


server._RATE_LIMITER = ClosingLimiter(0.0)
server.urllib.request.urlopen = interleave_upstream
try:
    server.fetch_json("https://example.invalid/history", "series")
    check("gate closed mid-flight is re-checked", False)
except server.UpstreamError as exc:
    check(
        "gate closed mid-flight is re-checked",
        exc.status == 429 and interleave_upstream.calls == 0,
        (exc.status, interleave_upstream.calls),
    )
finally:
    server.urllib.request.urlopen = original_urlopen
    server._RATE_LIMITER = original_limiter
    server._UPSTREAM_GATES.reset()


# ---------------------------------------------------------------------------
# Backing off by the numbers
# ---------------------------------------------------------------------------
# The published guidance for a 429: never pause less than 15 min, honour
# Retry-After, add jitter, escalate harder on a 403, slow the steady state back
# up while recovering, and cache whatever the upstream calls fresh.  Each rule
# below is pinned to the code that implements it.

check(
    "429 cooldown has a 15 min floor",
    server.MIN_RATE_LIMIT_COOLDOWN == 900.0 and server.RATE_LIMIT_COOLDOWN >= 900.0,
    (server.MIN_RATE_LIMIT_COOLDOWN, server.RATE_LIMIT_COOLDOWN),
)
check(
    "a 403 pause is longer than a 429 pause",
    server.FORBIDDEN_COOLDOWN > server.RATE_LIMIT_COOLDOWN
    and server.FORBIDDEN_MAX_COOLDOWN >= server.FORBIDDEN_COOLDOWN,
    (server.FORBIDDEN_COOLDOWN, server.FORBIDDEN_MAX_COOLDOWN),
)

jittered = server.RateLimitGate(60.0, 300.0, jitter=0.5, rng=lambda: 1.0)
check("jitter only lengthens the pause", jittered.block() == 90.0, jittered.remaining())
capped_jitter = server.RateLimitGate(200.0, 240.0, jitter=1.0, rng=lambda: 1.0)
check("jitter never exceeds the cap", capped_jitter.block() == 240.0)
plain_gate = server.RateLimitGate(60.0, 240.0, rng=lambda: 1.0)
check("no jitter keeps the exact pause", plain_gate.block() == 60.0)

# An endpoint that answers 429 to *every* anonymous caller is not "busy": once the
# streak reaches CLOSED_AFTER_BLOCKS the gate stops bumping into the ordinary cap
# and switches to a long window (a week by default).  Probing a closed endpoint
# every 4 h cannot reopen it, and Onvista's simple_chart_history has answered that
# 429 since 2026-12-04 -- still on 2026-12-08, from three networks, for every
# entity type -- while quote/performance_values stayed on 200.
closing = server.RateLimitGate(
    900.0, 14400.0, rng=lambda: 1.0, closed_after=3, closed_cooldown=604800.0
)


def expire(gate: server.RateLimitGate) -> None:
    """Move the cooldown into the past instead of sleeping through it.

    A shifted ``time.monotonic`` (host uptime) rather than a zeroed sentinel: on a
    machine up for less than the window a ``0.0`` would read as "a moment ago".
    """

    gate._until = time.monotonic() - 1.0


first_pause = closing.block()
expire(closing)
second_pause = closing.block()
check(
    "a repeated 429 doubles the pause before it counts as closed",
    (first_pause, second_pause) == (900.0, 1800.0) and closing.closed is False,
    (first_pause, second_pause, closing.state()),
)
expire(closing)
third_pause = closing.block()
check(
    "the third 429 in a row switches to the long window",
    third_pause == 604800.0 and closing.closed is True,
    (third_pause, closing.state()),
)
check(
    "the long window beats the ordinary cap and says so",
    third_pause > server.RATE_LIMIT_MAX_COOLDOWN
    and closing.state()["closed_cooldown_seconds"] == 604800.0
    and closing.state()["closed"] is True,
    closing.state(),
)
closed_text = server.cooldown_message(third_pause, 429, closed=True)
check(
    "a closed gate promises a probe, not a retry",
    "closed" in closed_text and "retrying in" not in closed_text,
    closed_text,
)
check(
    "a week reads as days, not as 168.0h",
    "7.0d" in closed_text,
    closed_text,
)
closing.note_success()
check(
    "a real answer reopens the endpoint and restarts the streak",
    closing.closed is False and closing.state()["consecutive_blocks"] == 0,
    closing.state(),
)
check(
    "the closed window can never undercut the ordinary cap",
    server.RateLimitGate(
        900.0, 14400.0, closed_after=1, closed_cooldown=60.0
    ).block()
    == 14400.0,
)
check(
    "the escalation is on by default and longer than the cap",
    server.CLOSED_AFTER_BLOCKS == 3
    and server.CLOSED_COOLDOWN >= server.RATE_LIMIT_MAX_COOLDOWN,
    (server.CLOSED_AFTER_BLOCKS, server.CLOSED_COOLDOWN),
)
scoped_closed = server.UpstreamGates(
    ("quotes", "series"), 900.0, 14400.0, closed_after=1, closed_cooldown=604800.0
)
scoped_closed.block("series")
check(
    "the closed pause is per scope, and the host gate never escalates",
    scoped_closed.closed() is True
    and scoped_closed.state()["closed"] is True
    and scoped_closed.state()["scopes"]["quotes"]["closed"] is False
    and scoped_closed.state()["host"]["closed"] is False,
    scoped_closed.state(),
)

# The recovery slowdown: a reopened quota is not an invitation to refill the
# fan-out, so the first requests after a block are spaced wider apart.
paced = server.UpstreamGates(
    ("quotes", "series"), 60.0, 600.0, slowdown=4.0, recovery=600.0
)
check("pace is steady state before any block", paced.pace_factor() == 1.0)
paced.block("series")
check("a closed gate alone does not change the pace", paced.pace_factor() == 1.0)
paced.note_success("series")
check(
    "first success after a block slows the pace",
    paced.pace_factor() == 4.0,
    paced.pace_factor(),
)
paced.reset()
check("reset drops the recovery window", paced.pace_factor() == 1.0)

widened = server.RateLimiter(10.0)
widened_start = time.monotonic()
widened.wait(4.0)
check(
    "rate limiter applies the slowdown factor",
    38.0 <= widened._next_start - widened_start <= 42.0,
    widened._next_start - widened_start,
)
not_faster = server.RateLimiter(10.0)
not_faster_start = time.monotonic()
not_faster.wait(0.1)
check(
    "rate limiter cannot be sped up",
    not_faster._next_start - not_faster_start >= 9.0,
    not_faster._next_start - not_faster_start,
)

# Cache-Control: max-age is a TTL floor, and no-store/no-cache must never be
# turned into one (Onvista's own 429 carries no-store).
check(
    "max-age parsed",
    server._cache_max_age({"Cache-Control": "private, max-age=600"}) == 600.0,
)
check(
    "max-age is capped",
    server._cache_max_age({"Cache-Control": "max-age=99999"})
    == server.UPSTREAM_MAX_AGE_CAP,
)
check(
    "max-age is case-insensitive",
    server._cache_max_age({"Cache-Control": "public, Max-Age=120"}) == 120.0,
)
check(
    "no-store is never a hint",
    server._cache_max_age({"Cache-Control": "no-store, max-age=600"}) is None,
)
check(
    "no-cache is never a hint",
    server._cache_max_age({"Cache-Control": "no-cache, max-age=600"}) is None,
)
check(
    "max-age=0 is not a hint",
    server._cache_max_age({"Cache-Control": "max-age=0"}) is None,
)
check("garbage max-age", server._cache_max_age({"Cache-Control": "max-age=abc"}) is None)
check("missing Cache-Control", server._cache_max_age(None) is None)

server._UPSTREAM_CACHE.reset()
server._UPSTREAM_CACHE.record("quotes", 1800.0)
check("cache hint recorded", server._UPSTREAM_CACHE.floor("quotes") == 1800.0)
check(
    "cache hint is per scope",
    server._UPSTREAM_CACHE.floor("series") == 0.0
    and server._UPSTREAM_CACHE.state() == {"quotes": 1800.0},
)
server._UPSTREAM_CACHE.record("quotes", None)
check(
    "a header-less response clears the hint",
    server._UPSTREAM_CACHE.floor("quotes") == 0.0,
)

# A hinted TTL lengthens the snapshot; it never shortens the configured one.
server._UPSTREAM_CACHE.record("quotes", 1800.0)
try:
    with tempfile.TemporaryDirectory() as tmp:
        hinted = server.MarketData(config, server.DiskCache(Path(tmp)))
        try:
            hinted.get_quotes(False)
            hinted_ttl = hinted._quotes.expires_at - time.monotonic()
            check(
                "upstream max-age raises the quote TTL",
                hinted_ttl > float(server.QUOTE_TTL) + 100.0,
                hinted_ttl,
            )
        finally:
            hinted.close()
finally:
    server._UPSTREAM_CACHE.reset()


# A 403 is not a quota on one endpoint: the client itself is refused, so every
# scope stops (that is the escalation the 429 guidance warns about).
class FakeStatus:
    """urlopen stand-in that answers with one HTTP status and headers."""

    def __init__(self, status: int, headers: dict[str, str] | None = None) -> None:
        self.status = status
        self.headers = headers or {}
        self.calls = 0

    def __call__(self, request, timeout=None):
        self.calls += 1
        headers = email.message.Message()
        for key, value in self.headers.items():
            headers[key] = value
        raise urllib.error.HTTPError(
            getattr(request, "full_url", "https://example.invalid"),
            self.status,
            f"HTTP {self.status}",
            headers,
            None,
        )


server._UPSTREAM_GATES.reset()
forbidden_upstream = FakeStatus(403)
server.urllib.request.urlopen = forbidden_upstream
try:
    try:
        server.fetch_json("https://example.invalid/quote", "quotes")
        check("fetch_json raises on 403", False)
    except server.UpstreamError as exc:
        check(
            "fetch_json raises on 403",
            exc.status == 403 and "403" in str(exc),
            (exc.status, str(exc)),
        )
    check("403 is not retried", forbidden_upstream.calls == 1, forbidden_upstream.calls)
    check(
        "403 pauses every scope",
        server._UPSTREAM_GATES.closed_scopes()
        == ["quotes", "series", "anchors", "daily"],
        server._UPSTREAM_GATES.closed_scopes(),
    )
    check(
        "403 pause is about an hour",
        server._UPSTREAM_GATES.pause_remaining("series") > 3500.0,
        server._UPSTREAM_GATES.pause_remaining("series"),
    )
    check(
        "the pause reports itself as a 403",
        server._UPSTREAM_GATES.pause_status() == 403,
    )
    check(
        "a 403 pause reports one block",
        server._UPSTREAM_GATES.pause_blocks() == 1,
        server._UPSTREAM_GATES.pause_blocks(),
    )
    check(
        "healthz exposes the host gate",
        server._UPSTREAM_GATES.state()["host"]["rate_limited"] is True
        and server._UPSTREAM_GATES.state()["host"]["status"] == 403,
        server._UPSTREAM_GATES.state()["host"],
    )
    for forbidden_scope in ("quotes", "series", "anchors"):
        try:
            server.fetch_json("https://example.invalid/history", forbidden_scope)
            check(f"{forbidden_scope} fails fast behind the 403 gate", False)
        except server.UpstreamError as exc:
            check(
                f"{forbidden_scope} fails fast behind the 403 gate",
                exc.status == 403 and forbidden_upstream.calls == 1,
                (exc.status, forbidden_upstream.calls),
            )
    delay_403 = server._retry_delay(
        [{"id": "world", "message": "HTTP 403", "status": 403}],
        partial=False,
        scope="quotes",
    )
    check("403 snapshot retry follows the host cooldown", delay_403 > 3500.0, delay_403)

    # The dashboard behind a closed host gate: every scope reports it, and the
    # payload says 403 (not 429) so the UI can word it as a refusal.
    def blocked_fetch_quote(instrument):
        server._UPSTREAM_GATES.check("quotes")
        return fake_fetch_quote(instrument)

    def blocked_fetch_history(instrument, upstream_range):
        server._UPSTREAM_GATES.check("series")
        return fake_fetch_history(instrument, upstream_range)

    server.fetch_quote = blocked_fetch_quote
    server.fetch_history = blocked_fetch_history
    # No anchors or daily series either: this is the "nothing cached anywhere"
    # case, and either backfill would otherwise give every card a price from disk.
    server.ANCHORS_ENABLED = False
    server.DAILY_ENABLED = False
    try:
        with tempfile.TemporaryDirectory() as tmp:
            blocked = server.MarketData(config, server.DiskCache(Path(tmp)))
            try:
                blocked_payload, blocked_status = blocked.dashboard("1m")
                check(
                    "a 403 pauses every scope in the payload",
                    blocked_payload["rate_limited"] is True
                    and blocked_payload["rate_limited_status"] == 403
                    and blocked_payload["rate_limited_scopes"]
                    == ["quotes", "series", "anchors", "daily"],
                    (
                        blocked_payload["rate_limited_status"],
                        blocked_payload["rate_limited_scopes"],
                    ),
                )
                check(
                    "a 403 is reported per instrument as 403",
                    bool(blocked_payload["errors"])
                    and all(
                        "403" in error["message"]
                        for error in blocked_payload["errors"]
                    ),
                    blocked_payload["errors"][:1],
                )
                check(
                    "a 403 payload carries the block count",
                    blocked_payload["rate_limited_blocks"] == 1,
                    blocked_payload["rate_limited_blocks"],
                )
                check(
                    "an empty cache behind a 403 answers 503",
                    blocked_status == 503
                    and blocked_payload["counts"]["available"] == 0,
                    (blocked_status, blocked_payload["counts"]),
                )
            finally:
                blocked.close()
    finally:
        server.ANCHORS_ENABLED = True
        server.DAILY_ENABLED = True
        server.fetch_quote = fake_fetch_quote
        server.fetch_history = fake_fetch_history
finally:
    server.urllib.request.urlopen = original_urlopen
    server._UPSTREAM_GATES.reset()

# A 5xx that names a wait is a quota-shaped answer, not something to retry into.
server._UPSTREAM_GATES.reset()
patient_upstream = FakeStatus(503, {"Retry-After": "1200"})
server.urllib.request.urlopen = patient_upstream
try:
    try:
        server.fetch_json("https://example.invalid/history", "series")
        check("503 with Retry-After stops the scope", False)
    except server.UpstreamError as exc:
        check(
            "503 with Retry-After stops the scope",
            exc.status == 503 and patient_upstream.calls == 1,
            (exc.status, patient_upstream.calls),
        )
    check(
        "503 Retry-After becomes the cooldown",
        server._UPSTREAM_GATES.remaining("series") > 1100.0,
        server._UPSTREAM_GATES.remaining("series"),
    )
    check(
        "a 503 pause stays inside its scope",
        server._UPSTREAM_GATES.remaining("quotes") == 0.0,
    )
finally:
    server.urllib.request.urlopen = original_urlopen
    server._UPSTREAM_GATES.reset()

# Without Retry-After a 5xx keeps the old behaviour: one retry, then give up.
saved_backoff = server.TRANSIENT_BACKOFF
server.TRANSIENT_BACKOFF = 0.0
plain_5xx = FakeStatus(500)
server.urllib.request.urlopen = plain_5xx
try:
    try:
        server.fetch_json("https://example.invalid/history", "series")
        check("a bare 5xx is retried once", False)
    except server.UpstreamError as exc:
        check(
            "a bare 5xx is retried once",
            exc.status == 500 and plain_5xx.calls == 2,
            (exc.status, plain_5xx.calls),
        )
    check(
        "a bare 5xx does not close the gate",
        server._UPSTREAM_GATES.remaining("series") == 0.0,
    )
finally:
    server.urllib.request.urlopen = original_urlopen
    server.TRANSIENT_BACKOFF = saved_backoff
    server._UPSTREAM_GATES.reset()


# ---------------------------------------------------------------------------
# Recorded chart history.  Onvista answers 429 to anonymous callers on its chart
# endpoint, so HistoryStore (the samples written on every quote poll) is the
# only line source left -- these checks cover the store itself and the fallback
# path the dashboard takes when the upstream series never arrives.
# ---------------------------------------------------------------------------
check(
    "every range declares a sample window",
    all("seconds" in window for window in server.RANGES.values()),
    sorted(server.RANGES),
)
check(
    "merge_samples unions and prefers the recorded sample",
    server.merge_samples([[1, 10.0], [2, 20.0]], [[2, 22.0], [3, 30.0]])
    == [[1, 10.0], [2, 22.0], [3, 30.0]],
)
check("merge_samples keeps an upstream-only line", server.merge_samples([[1, 5.0]], []) == [[1, 5.0]])

with tempfile.TemporaryDirectory() as tmp:
    store = server.HistoryStore(Path(tmp))
    check("history store is writable", store.writable is True, store.directory)
    check("history rejects a path-traversal id", store.path("../etc/passwd") is None)
    start = server.now_ms() - 600_000
    check("history append writes a sample", store.append({"world": (start, 100.0)}) == 1)
    check(
        "history append skips a repeated instant",
        store.append({"world": (start, 100.0)}) == 0,
    )
    store.append({"world": (start + 300_000, 101.0)})
    store.append({"world": (start + 600_000, 102.0)})
    expected = [[start, 100.0], [start + 300_000, 101.0], [start + 600_000, 102.0]]
    loaded = store.load("world")
    check("history load returns the samples in order", loaded == expected, loaded)
    check(
        "history load honours the window start",
        store.load("world", start + 300_000) == expected[1:],
        store.load("world", start + 300_000),
    )
    # A container killed mid-write leaves a partial line; that must be skipped
    # rather than taking every chart down with a JSONDecodeError.
    (store.directory / "bad.jsonl").write_text(
        "not json\n{\"t\":%d,\"v\":7}\n" % start, encoding="utf-8"
    )
    check("history skips a malformed line", store.load("bad") == [[start, 7.0]], store.load("bad"))
    stats = store.stats()
    check(
        "history stats count files and samples",
        stats["instruments"] == 2 and stats["samples"] == 4,
        stats,
    )
    check("history stats carry the first sample", isinstance(stats["stored_since"], str), stats)

# Compaction: a week at full resolution, hourly for four months, daily beyond.
with tempfile.TemporaryDirectory() as tmp:
    store = server.HistoryStore(Path(tmp))
    now_s = server.now_ms() / 1000.0
    stamps = [int((now_s - age) * 1000) for age in range(30 * 86400, 0, -900)]
    (store.directory / "world.jsonl").write_text(
        "".join(json.dumps({"t": stamp, "v": 1.0}) + "\n" for stamp in stamps),
        encoding="utf-8",
    )
    before = len(store.load("world"))
    store.compact(now_s)
    after = store.load("world")
    week_ago = (now_s - server.HISTORY_FULL_RESOLUTION) * 1000
    check("compaction thins the old part", len(after) < before, (before, len(after)))
    check("compaction keeps the newest sample", after[-1][0] == stamps[-1], after[-1])
    check(
        "compaction keeps a week at full resolution",
        [point[0] for point in after if point[0] >= week_ago]
        == [stamp for stamp in stamps if stamp >= week_ago],
        len(after),
    )
    older = [point for point in after if point[0] < week_ago]
    check(
        "compaction keeps one sample per hour in the older part",
        len(older) == len({stamp // 3600000 for stamp in stamps if stamp < week_ago}),
        len(older),
    )

with tempfile.TemporaryDirectory() as tmp:
    off = server.HistoryStore(Path(tmp), enabled=False)
    check("a disabled store writes nothing", off.append({"world": (server.now_ms(), 1.0)}) == 0)
    check("a disabled store loads nothing", off.load("world") == [])
    check("a disabled store reports itself", off.stats()["enabled"] is False, off.stats())

# ---------------------------------------------------------------------------
# Dated anchors.  simple_chart_history is closed to anonymous callers, but
# performance_values still answers: it returns the price at fixed offsets
# (1w .. 10y), which is what gives a range a shape before enough samples exist.
# ---------------------------------------------------------------------------
anchor_payload = {
    "dateW1Last": "2026-11-27",
    "lastPriceW1": 7297.49,
    "dateW4Last": "2026-11-04T00:00:00.000+00:00",
    "lastPriceW4": 7688.62,
    "dateM3Last": "2026-09-04",
    "lastPriceM3": "7718.6",
    "dateM6Last": "2026-06-04",
    "lastPriceM6": 7584.31,
    # The funds launched in 2025, so Onvista sends "" for the offsets it has no
    # price for -- and 0/None/garbage for a field it cannot fill.  All must be
    # dropped, or the chart draws a crash to zero.
    "dateY3Last": "",
    "lastPriceY3": "",
    "dateY5Last": "2021-12-03",
    "lastPriceY5": 0,
    "dateY7Last": None,
    "lastPriceY7": 4538.43,
    "dateY10Last": "not-a-date",
    "lastPriceY10": 3112.76,
}
parsed_anchors = server.parse_anchors(anchor_payload)
check(
    "parse_anchors keeps the offsets it can date",
    len(parsed_anchors) == 4,
    parsed_anchors,
)
check(
    "parse_anchors sorts them by date",
    [value for _stamp, value in parsed_anchors] == [7584.31, 7718.6, 7688.62, 7297.49],
    parsed_anchors,
)
check(
    "parse_anchors drops a blank date, a zero price and a garbage date",
    all(value > 0 for _stamp, value in parsed_anchors),
    parsed_anchors,
)
check(
    "parse_anchors reads a date without a time as UTC",
    parsed_anchors[-1][0]
    == int(datetime(2026, 11, 27, tzinfo=timezone.utc).timestamp() * 1000),
    parsed_anchors[-1],
)
try:
    server.parse_anchors([])
    check("parse_anchors rejects a non-object", False)
except server.UpstreamError:
    check("parse_anchors rejects a non-object", True)
check(
    "anchor_url asks performance_values, not the throttled chart endpoint",
    server.anchor_url(config.instruments["world"]).endswith(
        "/instruments/FUND/302303457/performance_values?range=1Y"
    ),
    server.anchor_url(config.instruments["world"]),
)
extrema = server.parse_anchors(
    {
        # dateW1Last sits a week before the last trading day, i.e. outside a
        # 7-day window; the 1W extrema are inside it, which is what gives the
        # shortest range a line on a fresh deployment.
        "dateW1High": "2026-12-02T12:00:00.000+00:00",
        "highPriceW1": 7427.36,
        "dateW1Low": "2026-12-04T12:00:00.000+00:00",
        "lowPriceW1": 7269.2,
        "dateM1High": "",
        "highPriceM1": 7681.29,
    }
)
check(
    "parse_anchors reads the dated window extrema too",
    [round(value, 2) for _stamp, value in extrema] == [7427.36, 7269.2],
    extrema,
)

check(
    "a fresh upstream series outranks the backfill",
    server.chart_source(upstream=30, samples=9, anchors=9, stale=False) == "upstream",
)
check(
    "a stale series is replaced by samples plus anchors",
    server.chart_source(upstream=30, samples=9, anchors=9, stale=True)
    == "local+anchors",
)
check(
    "samples on their own are still a local line",
    server.chart_source(upstream=0, samples=9, anchors=0, stale=False) == "local",
)
check(
    "anchors on their own backfill a fresh deployment",
    server.chart_source(upstream=0, samples=0, anchors=9, stale=False) == "anchors",
)
check(
    "one anchor plus one sample is a line",
    server.chart_source(upstream=0, samples=1, anchors=1, stale=True) == "anchors",
)
check(
    "a single point is not a line",
    server.chart_source(upstream=0, samples=1, anchors=0, stale=False) == "none"
    and server.chart_source(upstream=1, samples=0, anchors=0, stale=False) == "none",
)


with tempfile.TemporaryDirectory() as tmp:
    store = server.HistoryStore(Path(tmp))
    check(
        "history rejects a path-traversal anchor id",
        store.anchor_path("../etc/passwd") is None,
    )
    check("a missing anchor file is not an error", store.load_anchors("world") == [])
    anchor_fetched = server.now_ms()
    check(
        "anchors are written atomically",
        store.save_anchors(
            "world",
            [[anchor_fetched - 86400000, 90.0], [anchor_fetched, 95.0]],
            anchor_fetched,
        )
        is True,
    )
    check(
        "anchors load back in order",
        store.load_anchors("world")
        == [[anchor_fetched - 86400000, 90.0], [anchor_fetched, 95.0]],
        store.load_anchors("world"),
    )
    check(
        "anchors honour the window start",
        store.load_anchors("world", anchor_fetched) == [[anchor_fetched, 95.0]],
        store.load_anchors("world", anchor_fetched),
    )
    check(
        "a non-positive anchor is not written",
        store.save_anchors("nah", [[anchor_fetched, 0.0]], anchor_fetched) is False,
    )
    anchor_stats = store.stats()
    check(
        "history stats count the backfilled instruments",
        anchor_stats["anchor_instruments"] == 1
        and isinstance(anchor_stats["anchors_fetched_at"], str),
        anchor_stats,
    )
    (store.directory / "bad.anchors.json").write_text("not json", encoding="utf-8")
    check("a corrupt anchor file is ignored", store.load_anchors("bad") == [])

# The refetch cadence: once per ANCHOR_TTL, and never on a load that does not
# need it -- that is the difference between a backfill and a sampler.
with tempfile.TemporaryDirectory() as tmp:
    anchor_calls = []

    def counting_fetch_anchors(instrument):
        anchor_calls.append(instrument.id)
        return fake_fetch_anchors(instrument)

    server.fetch_anchors = counting_fetch_anchors
    try:
        store = server.HistoryStore(Path(tmp) / "state")
        data = server.MarketData(
            config, server.DiskCache(Path(tmp) / "cache"), history=store
        )
        try:
            # A timestamp is host uptime, so "not fetched yet" has to be a
            # sentinel -- with 0.0 this suite passed on a long-uptime host and
            # failed on a 2-minute-old CI runner, where ``now - 0.0`` is still
            # inside the 24 h TTL.
            check(
                "a fresh process has not backfilled yet",
                data._anchors_at == float("-inf"),
                data._anchors_at,
            )
            data.dashboard("1m")
            check(
                "the first dashboard backfills every instrument",
                len(anchor_calls) == len(config.instruments),
                len(anchor_calls),
            )
            data.dashboard("1w")
            check(
                "a load inside the TTL does not refetch the anchors",
                len(anchor_calls) == len(config.instruments),
                len(anchor_calls),
            )
            data._anchors_at = float("-inf")  # pretend the TTL has passed
            data.dashboard("1m")
            check(
                "the anchors are refetched once the TTL expires",
                len(anchor_calls) == 2 * len(config.instruments),
                len(anchor_calls),
            )
            server.ANCHORS_ENABLED = False
            data._anchors_at = float("-inf")
            data.dashboard("1m")
            check(
                "MARKETS_ANCHORS_ENABLED=0 stops the backfill",
                len(anchor_calls) == 2 * len(config.instruments),
                len(anchor_calls),
            )
        finally:
            server.ANCHORS_ENABLED = True
            data.close()
    finally:
        server.fetch_anchors = fake_fetch_anchors


# The dashboard has to draw a line from those samples when the chart endpoint is
# closed: same 429 as 2026-12-04, quotes still answering.
def closed_history(instrument, upstream_range):
    raise server.UpstreamError("HTTP 429 (Too many requests)", status=429)


with tempfile.TemporaryDirectory() as tmp:
    server._UPSTREAM_GATES.reset()
    store = server.HistoryStore(Path(tmp) / "state")
    recorded = server.now_ms()
    for age in (900_000, 600_000, 300_000, 0):
        store.append(
            {
                item_id: (recorded - age, 100.0 + age / 100000.0)
                for item_id in config.instruments
            }
        )
    data = server.MarketData(
        config, server.DiskCache(Path(tmp) / "cache"), history=store
    )
    server.fetch_history = closed_history
    # fetch_json opens the gate on the first 429; this fake bypasses it, so open
    # the same gate by hand to reproduce the deployed state.
    server._UPSTREAM_GATES.block("series", 600.0)
    try:
        payload, status = data.dashboard("1w")
        # Escalate that same gate to its long window.  The payload must then say
        # the endpoint is *closed* instead of promising a 4 h retry, and the
        # snapshot TTL is stretched to the same week so nothing re-probes between
        # the probes that cost a request each.
        for _ in range(server.CLOSED_AFTER_BLOCKS):
            expire(server._UPSTREAM_GATES.gate("series"))
            server._UPSTREAM_GATES.block("series")
        closed_payload, closed_status = data.dashboard("1w")
        closed_health = data.health()
    finally:
        server.fetch_history = fake_fetch_history
        server._UPSTREAM_GATES.reset()
    world = payload["instruments"]["world"]
    check("a closed chart endpoint still answers 200", status == 200, status)
    check(
        "a closed chart endpoint is drawn from the samples and the backfill",
        world["points_source"] == "local+anchors",
        world["points_source"],
    )
    check(
        "the backfill reaches back past the first recorded sample",
        world["window"]["first_ts"] <= recorded - 3 * 86400000 + 1000,
        (world["window"]["first_ts"], recorded),
    )
    check(
        "the recorded line has the samples plus the quote",
        len(world["points"]) >= 4,
        len(world["points"]),
    )
    check(
        "the window change is measured on the recorded line",
        isinstance(world["window"]["change_pct"], (int, float)),
        world["window"],
    )
    check(
        "the payload reports the recording",
        payload["history"]["used"] is True
        and payload["history"]["writable"] is True
        and payload["history"]["instruments"] == len(config.instruments),
        payload["history"],
    )
    check(
        "the payload reports the backfill",
        payload["history"]["anchors_used"] is True
        and payload["history"]["anchors_enabled"] is True
        and payload["history"]["anchor_instruments"] == len(config.instruments),
        payload["history"],
    )
    check(
        "the closed endpoint is still reported as rate-limited",
        payload["rate_limited"] is True and payload["rate_limited_scopes"] == ["series"],
        (payload["rate_limited"], payload["rate_limited_scopes"]),
    )
    check(
        "a closed endpoint is reported as closed, not as a 4 h retry",
        closed_status == 200
        and closed_payload["rate_limited_closed"] is True
        and closed_payload["upstream_retry_in_seconds"] > 86400,
        (
            closed_status,
            closed_payload.get("rate_limited_closed"),
            closed_payload.get("upstream_retry_in_seconds"),
        ),
    )
    check(
        "healthz marks the closed scope, and the charts still answer",
        closed_health["upstream"]["closed"] is True
        and closed_health["upstream"]["scopes"]["series"]["closed"] is True
        and closed_payload["instruments"]["world"]["points_source"] == "local+anchors",
        (closed_health["upstream"], closed_payload["instruments"]["world"]["points_source"]),
    )
    check(
        "healthz reports the recording too",
        data.health()["history"]["samples"] >= 4,
        data.health()["history"],
    )

# A fresh deployment has no samples at all, and the backfill alone must still
# draw a line -- otherwise the first month of a new install shows empty charts.
with tempfile.TemporaryDirectory() as tmp:
    server._UPSTREAM_GATES.reset()
    store = server.HistoryStore(Path(tmp) / "state")
    backfilled = server.now_ms()
    for item_id in config.instruments:
        store.save_anchors(
            item_id,
            [
                [backfilled - 90 * 86400000, 88.0],
                [backfilled - 30 * 86400000, 93.0],
                [backfilled - 7 * 86400000, 96.0],
            ],
            backfilled,
        )
    data = server.MarketData(
        config, server.DiskCache(Path(tmp) / "cache"), history=store
    )
    # Keep the refetch out of the way: this case is about what the stored
    # anchors alone can draw.
    data._anchors_at = time.monotonic()
    server.fetch_history = closed_history
    server._UPSTREAM_GATES.block("series", 600.0)
    try:
        anchors_payload, anchors_status = data.dashboard("3m")
    finally:
        server.fetch_history = fake_fetch_history
        server._UPSTREAM_GATES.reset()
        data.close()
    anchors_world = anchors_payload["instruments"]["world"]
    check(
        "a fresh deployment draws the backfilled anchors",
        anchors_world["points_source"] == "anchors",
        anchors_world["points_source"],
    )
    check(
        "the backfilled line has a measurable change",
        anchors_status == 200
        and isinstance(anchors_world["window"]["change_pct"], (int, float)),
        anchors_world["window"],
    )
    check(
        "the backfill is not reported as recorded history",
        anchors_payload["history"]["used"] is False
        and anchors_payload["history"]["anchors_used"] is True,
        anchors_payload["history"],
    )


# --------------------------------------------------------------- ledger series
# price-fetcher writes bean_folder/prices.bean (`DATE price SYMBOL VALUE EUR`),
# which is the only *dense* daily history the portfolio funds have while Onvista
# keeps its chart endpoint shut.  The parser must ignore the rest of that file (it
# is a personal ledger too) and a missing file must not raise.
ledger_ms = int(datetime(2026, 3, 3, tzinfo=timezone.utc).timestamp() * 1000)
check(
    "a price directive is a dated point",
    server.parse_ledger_line("2026-03-03 price MSCIG 10.881999969482422 EUR")
    == ("MSCIG", ledger_ms, 10.881999969482422),
    server.parse_ledger_line("2026-03-03 price MSCIG 10.881999969482422 EUR"),
)
check("the directive's date is midnight UTC", ledger_ms % 86400000 == 0, ledger_ms)
check(
    "something that is not a price directive is not a point",
    server.parse_ledger_line("2026-03-03 open Assets:Bank EUR") is None
    and server.parse_ledger_line("; generated by price-fetcher") is None
    and server.parse_ledger_line("") is None,
)
check(
    "a zero, impossible or unparseable price is dropped",
    server.parse_ledger_line("2026-03-03 price MSCIG 0 EUR") is None
    and server.parse_ledger_line("2026-13-03 price MSCIG 1 EUR") is None
    and server.parse_ledger_line("2026-03-03 price MSCIG abc EUR") is None,
)
check(
    "a price directive without a currency still parses",
    server.parse_ledger_line("2026-03-03 price MSCIG 12.5")
    == ("MSCIG", ledger_ms, 12.5),
)

with tempfile.TemporaryDirectory() as tmp:
    ledger_path = Path(tmp) / "prices.bean"
    ledger_path.write_text(
        "; generated by price-fetcher\n"
        "2026-03-03 price MSCIG 10.0 EUR\n"
        "2026-03-04 price MSCIG 11.0 EUR\n"
        "2026-03-05 price MSCIG 12.0 EUR\n",
        encoding="utf-8",
    )
    ledger = server.LedgerSeries(ledger_path)
    check(
        "the ledger exposes one series per commodity",
        [point[1] for point in ledger.points("MSCIG")] == [10.0, 11.0, 12.0],
        ledger.points("MSCIG"),
    )
    check("an unknown commodity has no series", ledger.points("NOPE") == [])
    check("an empty commodity name has no series", ledger.points("") == [])
    check(
        "the ledger reports what it read",
        ledger.stats()["available"] is True
        and ledger.stats()["instruments"] == 1
        and ledger.stats()["points"] == 3
        and ledger.stats()["symbols"] == ["MSCIG"],
        ledger.stats(),
    )
    check(
        "a window filters the ledger by date",
        len(ledger.points("MSCIG", ledger_ms + 86400000)) == 2,
        ledger.points("MSCIG", ledger_ms + 86400000),
    )
    ledger_path.write_text("2026-04-01 price MSCIG 20.0 EUR\n", encoding="utf-8")
    check(
        "a rewritten ledger is re-read",
        [point[1] for point in ledger.points("MSCIG")] == [20.0],
        ledger.points("MSCIG"),
    )
    check(
        "a missing ledger is not an error",
        server.LedgerSeries(Path(tmp) / "absent.bean").stats()["available"] is False,
    )
    # A ledger this process cannot read used to be indistinguishable from a
    # missing one: price-fetcher writes prices.bean as uid 1000 and the container
    # reads it as uid 10001, so an owner-only mode (mktemp's 0600, which the
    # writer preserved) produced available=false with nothing explaining it.
    if os.geteuid() != 0:
        unreadable = Path(tmp) / "unreadable.bean"
        unreadable.write_text("2026-03-03 price MSCIG 10.0 EUR\n", encoding="utf-8")
        unreadable.chmod(0o000)
        try:
            blocked = server.LedgerSeries(unreadable)
            blocked_stats = blocked.stats()
            check(
                "an unreadable ledger says why it is empty",
                blocked_stats["available"] is False
                and isinstance(blocked_stats["error"], str)
                and "unreadable.bean" in blocked_stats["error"],
                blocked_stats,
            )
            unreadable.chmod(0o644)
            again = blocked.stats()
            check(
                "the error clears once the ledger is readable",
                again["available"] is True and again["error"] is None,
                again,
            )
        finally:
            unreadable.chmod(0o644)

check(
    "the fund ledger is its own source name",
    server.chart_source(upstream=0, samples=0, anchors=0, stale=False, ledger=190)
    == "ledger",
    server.chart_source(upstream=0, samples=0, anchors=0, stale=False, ledger=190),
)
check(
    "every contributing source is named",
    server.chart_source(upstream=0, samples=4, anchors=9, stale=True, ledger=190)
    == "local+ledger+anchors"
    and server.chart_source(upstream=0, samples=0, anchors=9, stale=True, ledger=2)
    == "ledger+anchors",
    (
        server.chart_source(upstream=0, samples=4, anchors=9, stale=True, ledger=190),
        server.chart_source(upstream=0, samples=0, anchors=9, stale=True, ledger=2),
    ),
)
check(
    "a single ledger point is not a line",
    server.chart_source(upstream=0, samples=0, anchors=0, stale=False, ledger=1)
    == "none",
)
check(
    "a fresh upstream series still outranks the ledger",
    server.chart_source(upstream=30, samples=4, anchors=9, stale=False, ledger=190)
    == "upstream",
)

with tempfile.TemporaryDirectory() as tmp:
    server._UPSTREAM_GATES.reset()
    ledger_path = Path(tmp) / "prices.bean"
    midnight = datetime.now(timezone.utc).replace(
        hour=0, minute=0, second=0, microsecond=0
    )
    lines = []
    for back in range(40):
        day = (midnight - timedelta(days=back)).strftime("%Y-%m-%d")
        lines.append(f"{day} price MSCIG {10.0 + back / 10.0} EUR")
        lines.append(f"{day} price EMIM {12.0 + back / 10.0} EUR")
    ledger_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    store = server.HistoryStore(Path(tmp) / "state")
    data = server.MarketData(
        config,
        server.DiskCache(Path(tmp) / "cache"),
        history=store,
        ledger=server.LedgerSeries(ledger_path),
    )
    server.fetch_history = closed_history
    server._UPSTREAM_GATES.block("series", 600.0)
    try:
        payload, status = data.dashboard("3m")
        health = data.health()
    finally:
        server.fetch_history = fake_fetch_history
        server._UPSTREAM_GATES.reset()
        data.close()
    world = payload["instruments"]["world"]
    sp500 = payload["instruments"]["sp500"]
    check(
        "a closed chart endpoint still draws the funds from the ledger",
        status == 200
        and world["points_source"] in {"ledger", "ledger+anchors"}
        and len(world["points"]) >= 40,
        (status, world["points_source"], len(world["points"])),
    )
    check(
        "the ledger line covers the window instead of starting at the deploy",
        world["window"]["first_ts"] <= server.now_ms() - 39 * 86400000,
        world["window"],
    )
    check(
        "an instrument without a ledger symbol does not claim one",
        "ledger" not in sp500["points_source"],
        sp500["points_source"],
    )
    check(
        "only the mapped instruments are read from the ledger",
        payload["history"]["ledger"]["symbols"] == ["EMIM", "MSCIG"]
        and payload["history"]["ledger"]["instruments"] == 2,
        payload["history"]["ledger"],
    )
    check(
        "the payload reports the ledger",
        payload["history"]["ledger_used"] is True
        and payload["history"]["ledger"]["available"] is True,
        payload["history"],
    )
    check(
        "healthz reports the ledger too",
        health["history"]["ledger"]["available"] is True
        and health["history"]["ledger"]["points"] == 80,
        health["history"]["ledger"],
    )


# ------------------------------------------------------- daily series backfill
# Onvista's *_history family is closed to anonymous callers and its anchors carry
# about 14 dates a year, so the markets tab had no line at all for 1W and a
# straight stub for 1Y (reported 2026-12-08).  The daily backfill is the answer
# rather than another workaround: one Yahoo Finance chart series per instrument,
# ~1250 daily closes each, kept on disk so a throttled day still draws.
yahoo_payload = {
    "chart": {
        "result": [
            {
                "meta": {"currency": "USD", "symbol": "^GSPC"},
                "timestamp": [
                    1764547200,  # 2025-12-01
                    1764633600,
                    1764720000,  # a holiday: the close is null
                    1764806400,
                    1764892800,  # a bad print: Yahoo sends 0
                ],
                "indicators": {
                    "quote": [{"close": [7000.5, 7010.25, None, 7020.0, 0]}]
                },
            }
        ],
        "error": None,
    }
}
daily_points, daily_currency = server.parse_yahoo_series(yahoo_payload)
check(
    "a Yahoo series is one point per trading day",
    [round(value, 2) for _stamp, value in daily_points] == [7000.5, 7010.25, 7020.0],
    daily_points,
)
check(
    "a daily series keeps its currency",
    daily_currency == "USD",
    daily_currency,
)
check(
    "epoch seconds become millisecond points",
    daily_points[0][0] == 1764547200000,
    daily_points[0],
)
check(
    "a null close and a zero print are dropped, not drawn as a crash",
    0.0 not in [value for _stamp, value in daily_points],
    daily_points,
)
for label, broken in (
    ("not an object", []),
    ("no chart block", {}),
    ("a chart-level error", {"chart": {"error": {"description": "Not Found"}}}),
    ("no result", {"chart": {"result": [], "error": None}}),
    (
        "no timestamps",
        {"chart": {"result": [{"timestamp": None}], "error": None}},
    ),
    (
        "no quote series",
        {"chart": {"result": [{"timestamp": [1], "indicators": {}}], "error": None}},
    ),
    (
        "no closes",
        {
            "chart": {
                "result": [
                    {"timestamp": [1764547200], "indicators": {"quote": [{}]}}
                ],
                "error": None,
            }
        },
    ),
):
    try:
        server.parse_yahoo_series(broken)
        check(f"parse_yahoo_series rejects {label}", False)
    except server.UpstreamError:
        check(f"parse_yahoo_series rejects {label}", True)

one_day_ms = 86400000
check(
    "invert turns EUR/USD into USD/EUR",
    server.compose_daily([[BASE_MS, 1.25]], invert=True) == [[BASE_MS, 0.8]],
    server.compose_daily([[BASE_MS, 1.25]], invert=True),
)
check(
    "divide_by converts into the unit the card prints",
    [round(point[1], 2) for point in server.compose_daily(
        [[BASE_MS, 3792.1]], reference=[[BASE_MS, 1.0871]]
    )]
    == [3488.27],
    server.compose_daily([[BASE_MS, 3792.1]], reference=[[BASE_MS, 1.0871]]),
)
check(
    "the closest reference stamp wins, in either direction",
    server.compose_daily(
        [[BASE_MS, 10.0]],
        # two days back vs one day ahead: the nearer (later) rate is the one used
        reference=[[BASE_MS - 2 * one_day_ms, 5.0], [BASE_MS + one_day_ms, 4.0]],
    )
    == [[BASE_MS, 2.5]],
    server.compose_daily(
        [[BASE_MS, 10.0]],
        reference=[[BASE_MS - 2 * one_day_ms, 5.0], [BASE_MS + one_day_ms, 4.0]],
    ),
)
check(
    "a reference a month away is refused instead of guessed",
    server.compose_daily(
        [[BASE_MS, 10.0]], reference=[[BASE_MS + 30 * one_day_ms, 2.0]]
    )
    == [],
)
check(
    "an empty reference series draws nothing",
    server.compose_daily([[BASE_MS, 10.0]], reference=[]) == [],
)
check(
    "a flat series is its own whole line",
    server.compose_daily([[BASE_MS, 10.0]]) == [[BASE_MS, 10.0]],
)
check(
    "daily_url percent-encodes the ticker",
    server.daily_url("^GSPC").endswith("/%5EGSPC?range=5y&interval=1d")
    and "/BZ%3DF?" in server.daily_url("BZ=F")
    and "/EURUSD%3DX?" in server.daily_url("EURUSD=X"),
    (server.daily_url("^GSPC"), server.daily_url("BZ=F")),
)
daily_scope = []
saved_fetch_json = server.fetch_json


def recording_fetch_json(url, scope, headers=None):
    daily_scope.append((url, scope, (headers or {}).get("User-Agent")))
    return yahoo_payload


server.fetch_json = recording_fetch_json
try:
    daily_record = REAL_FETCH_DAILY_SYMBOL("^GSPC")
finally:
    server.fetch_json = saved_fetch_json
check(
    "the daily backfill uses its own gate scope and the bare UA",
    daily_scope
    == [
        (
            "https://query1.finance.yahoo.com/v8/finance/chart/%5EGSPC"
            "?range=5y&interval=1d",
            "daily",
            "Mozilla/5.0",
        )
    ],
    daily_scope,
)
check(
    "a fetched daily series carries its symbol and currency",
    daily_record["symbol"] == "^GSPC"
    and daily_record["currency"] == "USD"
    and len(daily_record["points"]) == 3,
    daily_record,
)
check(
    "the daily backfill has a registered rate-limit gate",
    "daily" in server._UPSTREAM_GATES.state()["scopes"],
    sorted(server._UPSTREAM_GATES.state()["scopes"]),
)

check(
    "every markets instrument has a daily series and no fund does",
    {item.id: item.daily.key() for item in config.instruments.values() if item.daily}
    == {
        "sp500": "^GSPC",
        "nasdaq": "^IXIC",
        "brent": "BZ=F",
        "gold_eur": "GC=F/EURUSD=X",
        "usdeur": "EURUSD=X!invert",
        "btc_eur": "BTC-EUR",
    },
    {item.id: item.daily.key() for item in config.instruments.values() if item.daily},
)
check(
    "a derived series lists the symbols it needs",
    config.instruments["gold_eur"].daily.symbols() == ("GC=F", "EURUSD=X")
    and config.instruments["usdeur"].daily.symbols() == ("EURUSD=X",),
    config.instruments["gold_eur"].daily.symbols(),
)
with tempfile.TemporaryDirectory() as tmp:
    store = server.HistoryStore(Path(tmp))
    check(
        "a daily series has its own document per instrument",
        store.daily_path("sp500") == store.directory / "sp500.daily.json",
        store.daily_path("sp500"),
    )
    check(
        "a missing daily document is not an error",
        store.load_daily("sp500", "^GSPC") == [],
    )
    daily_stamp = server.now_ms()
    check(
        "the daily series is written atomically",
        store.save_daily(
            "sp500",
            [[daily_stamp - one_day_ms, 7000.0], [daily_stamp, 7010.0]],
            daily_stamp,
            "^GSPC",
        )
        is True,
    )
    check(
        "the daily series loads back in order",
        store.load_daily("sp500", "^GSPC")
        == [[daily_stamp - one_day_ms, 7000.0], [daily_stamp, 7010.0]],
        store.load_daily("sp500", "^GSPC"),
    )
    check(
        "the daily series honours the window start",
        store.load_daily("sp500", "^GSPC", daily_stamp) == [[daily_stamp, 7010.0]],
        store.load_daily("sp500", "^GSPC", daily_stamp),
    )
    check(
        "a document fetched for another symbol is refused",
        store.load_daily("sp500", "^IXIC") == [],
        store.load_daily("sp500", "^IXIC"),
    )
    check(
        "a non-positive daily close is not written",
        store.save_daily("nah", [[daily_stamp, 0.0]], daily_stamp, "NOPE") is False,
    )
    daily_stats = store.stats()
    check(
        "history stats count the daily series",
        daily_stats["daily_instruments"] == 1
        and daily_stats["daily_points"] == 2
        and isinstance(daily_stats["daily_fetched_at"], str),
        daily_stats,
    )
    # The two documents live side by side: an anchor file must not shadow the
    # daily series of the same instrument.
    store.save_anchors(
        "sp500", [[daily_stamp - one_day_ms, 1.0], [daily_stamp, 2.0]], daily_stamp
    )
    check(
        "anchors and the daily series coexist",
        len(store.load_anchors("sp500")) == 2
        and len(store.load_daily("sp500", "^GSPC")) == 2,
        (store.load_anchors("sp500"), store.load_daily("sp500", "^GSPC")),
    )
    (store.directory / "bad.daily.json").write_text("not json", encoding="utf-8")
    check(
        "a corrupt daily document is ignored",
        store.load_daily("bad", "ANY") == [],
    )


# The refetch cadence, and what the cards do with the series: one request per
# distinct symbol (gold needs its FX reference, EUR/USD is shared), then nothing
# until the TTL expires -- and never a probe when the whole thing is switched off.
DAILY_SYMBOLS = ["BTC-EUR", "BZ=F", "EURUSD=X", "GC=F", "^GSPC", "^IXIC"]
with tempfile.TemporaryDirectory() as tmp:
    daily_calls = []

    def counting_fetch_daily_symbol(symbol):
        daily_calls.append(symbol)
        return fake_fetch_daily_symbol(symbol)

    server.fetch_daily_symbol = counting_fetch_daily_symbol
    server._UPSTREAM_GATES.reset()
    try:
        store = server.HistoryStore(Path(tmp) / "state")
        data = server.MarketData(
            config, server.DiskCache(Path(tmp) / "cache"), history=store
        )
        try:
            check(
                "a fresh process has not backfilled the daily series yet",
                data._daily_at == float("-inf"),
                data._daily_at,
            )
            data.dashboard("1m")
            check(
                "the first dashboard fetches each distinct symbol once",
                sorted(daily_calls) == DAILY_SYMBOLS,
                daily_calls,
            )
            data.dashboard("1w")
            check(
                "a load inside the TTL does not refetch the series",
                len(daily_calls) == len(DAILY_SYMBOLS),
                len(daily_calls),
            )
            data._daily_at = float("-inf")  # pretend the TTL has passed
            data.dashboard("1m")
            check(
                "the series are refetched once the TTL expires",
                len(daily_calls) == 2 * len(DAILY_SYMBOLS),
                len(daily_calls),
            )
            server.DAILY_ENABLED = False
            data._daily_at = float("-inf")
            data.dashboard("1m")
            check(
                "MARKETS_DAILY_ENABLED=0 stops the backfill",
                len(daily_calls) == 2 * len(DAILY_SYMBOLS),
                len(daily_calls),
            )
        finally:
            server.DAILY_ENABLED = True
            data.close()
    finally:
        server.fetch_daily_symbol = fake_fetch_daily_symbol
        server._UPSTREAM_GATES.reset()

def fixed_fetch_anchors(instrument):
    """Anchors that reach further back than the 60-day daily series on purpose."""

    now = server.now_ms()
    return {
        "id": instrument.id,
        "points": [
            [now - 200 * one_day_ms, 90.0],
            [now - 30 * one_day_ms, 95.0],
            [now - 3 * one_day_ms, 98.0],
        ],
        "fetched_at": now,
    }


with tempfile.TemporaryDirectory() as tmp:
    server._UPSTREAM_GATES.reset()
    server.fetch_anchors = fixed_fetch_anchors
    server.fetch_history = closed_history
    server._UPSTREAM_GATES.block("series", 600.0)
    store = server.HistoryStore(Path(tmp) / "state")
    data = server.MarketData(
        config, server.DiskCache(Path(tmp) / "cache"), history=store
    )
    try:
        payload, status = data.dashboard("1y")
        health = data.health()
    finally:
        data.close()
        server.fetch_history = fake_fetch_history
        server.fetch_anchors = fake_fetch_anchors
        server._UPSTREAM_GATES.reset()
    sp500 = payload["instruments"]["sp500"]
    sp500_values = [round(point[1], 2) for point in sp500["points"]]
    check(
        "the markets card is drawn from the daily series",
        status == 200 and "daily" in sp500["points_source"].split("+"),
        (status, sp500["points_source"]),
    )
    check(
        "the daily series covers the whole window, not the deploy date",
        sp500["window"]["first_ts"] <= server.now_ms() - 59 * one_day_ms,
        sp500["window"],
    )
    check(
        "an older anchor still reaches further back than the series",
        90.0 in sp500_values,
        sp500_values[:4],
    )
    check(
        "anchors inside the daily window are dropped, not interleaved",
        95.0 not in sp500_values and 98.0 not in sp500_values,
        sp500_values,
    )
    check(
        "the funds do not claim a daily series",
        "daily" not in payload["instruments"]["world"]["points_source"].split("+"),
        payload["instruments"]["world"]["points_source"],
    )
    check(
        "the payload reports the daily backfill",
        payload["history"]["daily_used"] is True
        and payload["history"]["daily_enabled"] is True
        and payload["history"]["daily"]["instruments"] == len(DAILY_SYMBOLS)
        and payload["history"]["daily"]["points"] >= 6 * 60,
        payload["history"]["daily"],
    )
    check(
        "the payload names the symbol each series was fetched for",
        payload["history"]["daily"]["sources"]["usdeur"] == "EURUSD=X!invert",
        payload["history"]["daily"]["sources"],
    )
    check(
        "healthz reports the daily backfill too",
        health["history"]["daily"]["expected"] == len(DAILY_SYMBOLS)
        and health["history"]["daily"]["error"] is None
        and health["history"]["daily_points"] >= 6 * 60,
        health["history"]["daily"],
    )
    check(
        "a live quote is not labelled stale just because the chart endpoint is",
        payload["instruments"]["sp500"]["stale"] is False
        and payload["instruments"]["sp500"]["series_stale"] is True,
        (
            payload["instruments"]["sp500"]["stale"],
            payload["instruments"]["sp500"]["series_stale"],
        ),
    )


print()
if failures:
    print(f"{len(failures)} FAILURE(S): {failures}")
    sys.exit(1)
print("ALL CHECKS PASSED")