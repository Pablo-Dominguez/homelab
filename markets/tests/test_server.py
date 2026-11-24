#!/usr/bin/env python3
"""Offline behavioural checks for markets/server.py (no upstream calls).

Run from anywhere:  python3 markets/tests/test_server.py

Everything is stdlib: the parsers, the cache and the HTTP handler are exercised
against fake fetch functions, so this needs neither Docker nor network access.
It is excluded from the image build (markets/.dockerignore) and is not wired
into start-homelab.sh; tests/status/test_markets.sh covers the deployed
container instead.
"""
import json
import socket
import sys
import tempfile
import threading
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

print()
if failures:
    print(f"{len(failures)} FAILURE(S): {failures}")
    sys.exit(1)
print("ALL CHECKS PASSED")
