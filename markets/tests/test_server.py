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
import socket
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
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


server.fetch_quote = fake_fetch_quote
server.fetch_history = fake_fetch_history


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

    def wait(self) -> None:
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


print()
if failures:
    print(f"{len(failures)} FAILURE(S): {failures}")
    sys.exit(1)
print("ALL CHECKS PASSED")