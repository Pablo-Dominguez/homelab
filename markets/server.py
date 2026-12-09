#!/usr/bin/env python3
"""Markets dashboard: Onvista quotes and chart history behind a small JSON API.

The service is deliberately dependency-free (stdlib only) and read-only with
respect to its inputs: it serves a static UI plus two JSON endpoints and keeps
an on-disk cache so a restart or a short upstream outage does not blank the
dashboard.
"""

from __future__ import annotations

import bisect
import json
import logging
import math
import os
import random
import re
import signal
import socket
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from concurrent.futures import ThreadPoolExecutor, wait
from dataclasses import dataclass, field
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

LOG = logging.getLogger("markets")

VERSION = "1.0.0"
SERVICE_NAME = "markets"

BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"

ONVISTA_API = "https://api.onvista.de/api/v1"
ONVISTA_REFERER = "https://www.onvista.de/"
USER_AGENT = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
# The daily backfill (DAILY_* below) asks a second host, and the two hosts want
# opposite clients: Onvista answers this browser UA and refuses the Python one,
# while Yahoo's edge throttles per (client IP, User-Agent) bucket and on
# 2026-12-08 answered the long browser UA string to ^GSPC once and then 429'd
# every symbol -- futures, FX and crypto included -- while the *bare*
# "Mozilla/5.0" got 200 for all seven series (^GSPC, ^IXIC, BZ=F, GC=F,
# EURUSD=X, BTC-EUR) and kept answering on repeats.  curl/urllib/wget UA
# strings and no UA at all were refused.  Hence two UAs, never one shared one.
YAHOO_API = "https://query1.finance.yahoo.com/v8/finance/chart"
YAHOO_USER_AGENT = "Mozilla/5.0"
YAHOO_HEADERS = {
    "User-Agent": YAHOO_USER_AGENT,
    "Accept": "application/json, text/plain, */*",
    "Accept-Encoding": "identity",
    "Connection": "close",
}


def _env_str(name: str, default: str) -> str:
    value = os.environ.get(name)
    return default if value is None or value == "" else value


def _env_int(name: str, default: int, minimum: int = 0) -> int:
    try:
        value = int(_env_str(name, str(default)))
    except ValueError:
        LOG.warning("%s is not an integer; using %s", name, default)
        return default
    return max(minimum, value)


def _env_float(name: str, default: float, minimum: float = 0.0) -> float:
    try:
        value = float(_env_str(name, str(default)))
    except ValueError:
        LOG.warning("%s is not a number; using %s", name, default)
        return default
    return max(minimum, value)


CONFIG_PATH = Path(_env_str("MARKETS_CONFIG", str(BASE_DIR / "instruments.json")))
CACHE_DIR = Path(_env_str("MARKETS_CACHE_DIR", str(BASE_DIR / "cache")))
# Where the chart history this service records itself is kept (see HistoryStore).
# The container's tmpfs cache is the fallback, so a bare `python server.py` and a
# deployment without a bind mount both work -- they just forget the line on a
# restart.  docker-compose.services.yml points it at /state, a bind mount on the
# data drive, which is what makes the series outlive a container.
STATE_DIR_ENV = _env_str("MARKETS_STATE_DIR", "")
BIND_ADDRESS = _env_str("MARKETS_BIND", "0.0.0.0")
LISTEN_PORT = _env_int("MARKETS_PORT", 8080, 1)
PREFER_IPV4 = _env_str("MARKETS_PREFER_IPV4", "1").strip().lower() not in {
    "0",
    "false",
    "no",
    "off",
}
UPSTREAM_TIMEOUT = _env_float("MARKETS_UPSTREAM_TIMEOUT", 8.0, 1.0)
UPSTREAM_WORKERS = _env_int("MARKETS_UPSTREAM_WORKERS", 8, 1)
UPSTREAM_MIN_INTERVAL = _env_float("MARKETS_UPSTREAM_MIN_INTERVAL", 0.10, 0.0)
REQUEST_DEADLINE = _env_float("MARKETS_REQUEST_DEADLINE", 20.0, 1.0)
QUOTE_TTL = _env_int("MARKETS_QUOTE_TTL", 300, 30)
# Onvista closed simple_chart_history to anonymous callers on 2026-12-04, so the
# history this dashboard can still rely on is the history it records itself:
# every successful quote poll appends one sample per instrument (HistoryStore).
# The interval decides how densely that line is sampled -- it is deliberately not
# shorter than QUOTE_TTL, because a new sample needs a new quote to exist.
HISTORY_ENABLED = _env_str("MARKETS_HISTORY_ENABLED", "1").strip().lower() not in {
    "0",
    "false",
    "no",
    "off",
}
HISTORY_MIN_INTERVAL = _env_float("MARKETS_HISTORY_MIN_INTERVAL", 240.0, 30.0)
# The recorded line used to grow only while someone had the dashboard open, so a
# week without a visit recorded nothing at all (measured 2026-12-07: one point per
# visit, not per 4 min).  This timer drives the same quote poll a visitor would
# have triggered -- ``get_quotes(False)`` answers from the snapshot until it
# expires, so it fetches no more often than a always-open browser did (once per
# ``QUOTE_TTL`` or the upstream's ``Cache-Control: max-age``, whichever is
# longer); it only removes the "somebody must be watching" condition.  It is not
# a quota-spending sampler: it never asks for a chart series and never bypasses a
# gate.  ``MARKETS_SAMPLE_INTERVAL=0`` leaves the thread off.
SAMPLE_INTERVAL = _env_float("MARKETS_SAMPLE_INTERVAL", 900.0, 0.0)
# Compaction keeps 7 days at full resolution, four months hourly and everything
# older daily: about 5k samples per instrument per year instead of 130k, so a
# file that is appended to forever still stays in the tens of kilobytes.
HISTORY_FULL_RESOLUTION = 7 * 86400
HISTORY_HOURLY_UNTIL = 120 * 86400
HISTORY_COMPACT_INTERVAL = 86400.0
# The rest of Onvista's history family is still open: ``performance_values``
# answers 200 to anonymous callers (verified 2026-12-07 for FUND, INDEX,
# COMMODITY, PRECIOUS_METAL, CURRENCY and CRYPTO) and returns the price at a
# handful of *dated* offsets -- 1w, 1m, 3m, 6m, 52w, 3y, 5y, 7y, 10y and the
# last year-end.  Ten requests a day therefore backfill every range that the
# samples recorded here cannot cover yet: without it a 1m chart starts at the
# deploy date and a 1y chart is a straight stub.
ANCHORS_ENABLED = _env_str("MARKETS_ANCHORS_ENABLED", "1").strip().lower() not in {
    "0",
    "false",
    "no",
    "off",
}
ANCHOR_TTL = _env_float("MARKETS_ANCHOR_TTL", 86400.0, 300.0)
# The anchors cover a year, so ask for a year; the longer offsets (3y..10y) come
# with it, which is what gives MAX a shape beyond the 52w anchor.
ANCHOR_UPSTREAM_RANGE = "1Y"
# The dated prices, as ``performance_values`` names them: one ``date*`` field per
# price field.  A fund that launched last year simply renders the offsets it has
# as empty strings, which parse_time() drops.
ANCHOR_FIELDS = (
    ("dateW1Last", "lastPriceW1"),
    ("dateW4Last", "lastPriceW4"),
    ("dateM3Last", "lastPriceM3"),
    ("dateM6Last", "lastPriceM6"),
    ("dateW52Last", "lastPriceW52"),
    ("dateY3Last", "lastPriceY3"),
    ("dateY5Last", "lastPriceY5"),
    ("dateY7Last", "lastPriceY7"),
    ("dateY10Last", "lastPriceY10"),
    ("dateCyLast", "lastPriceCy"),
    # The extrema of the two short windows, at their own dates.  Without them a
    # 1W chart stays empty until the samples recorded here add up: ``dateW1Last``
    # means "a week before the last *trading* day", so it is usually 7-10 days
    # old and falls outside a 7-day window, while ``dateW1High``/``dateW1Low``
    # are inside it by construction.
    ("dateW1High", "highPriceW1"),
    ("dateW1Low", "lowPriceW1"),
    ("dateM1High", "highPriceM1"),
    ("dateM1Low", "lowPriceM1"),
)

# The dense history for the six instruments that are *not* in the fund ledger:
# one Yahoo Finance chart series each (^GSPC, ^IXIC, BZ=F, GC=F, EURUSD=X,
# BTC-EUR), ~1250 daily closes over five years per instrument.  This is the
# answer to Onvista's closed ``*_history`` family rather than another workaround
# for it: the anchors carry about 14 dates a year and the samples recorded here
# start at the deploy date, so a 1Y markets chart was a smooth stub between two
# anchors and a 1W chart had no line at all (reported 2026-12-08).
#
# One request per instrument per TTL -- a backfill, not a sampler -- and every
# series is kept on disk, so a throttled or unreachable day draws the last good
# line instead of an empty card.  ``MARKETS_DAILY_ENABLED=0`` turns it off.
DAILY_ENABLED = _env_str("MARKETS_DAILY_ENABLED", "1").strip().lower() not in {
    "0",
    "false",
    "no",
    "off",
}
DAILY_TTL = _env_float("MARKETS_DAILY_TTL", 21600.0, 300.0)
DAILY_UPSTREAM_RANGE = "5y"
DAILY_UPSTREAM_INTERVAL = "1d"
# How far a derived series may sit from the reference it is divided by and still
# use that day's rate: gold in EUR is GC=F / EURUSD=X, and a futures close and a
# 00:00 FX fix are not stamped at the same instant.  A week is generous and
# still refuses to pair a stale rate with a fresh price.
DAILY_REFERENCE_TOLERANCE = 7 * 86400 * 1000

# The portfolio funds' daily NAV history already exists inside this stack: the
# price-fetcher container writes ``bean_folder/prices.bean`` from Yahoo, one
# ``DATE price SYMBOL VALUE EUR`` line per trading day per fund since 2026-03.
# That is the only *dense* history available for them -- Onvista's ``*_history``
# family is closed to anonymous callers, its ``performance_values`` anchors carry
# about 14 dates a year, and the samples recorded here start at the deploy date --
# so a 1Y fund chart was a straight stub while the ledger next door held ~190
# points.  Only that one file is mounted, never the whole ``bean_folder``: the
# rest of it is the personal ledger (git-crypt protected) and nothing here needs
# it.  A missing, empty or unreadable file is not an error: the funds simply fall
# back to the anchors and the recorded samples.
LEDGER_FILE = Path(_env_str("MARKETS_LEDGER_FILE", "/ledger/prices.bean"))

MAX_UPSTREAM_BYTES = _env_int("MARKETS_MAX_UPSTREAM_BYTES", 8 * 1024 * 1024, 1024)
CACHE_RETRY_AFTER_FAILURE = 30
CACHE_RETRY_AFTER_PARTIAL = 60
# Onvista throttles per client IP (HTTP 429, "Too many requests").  A quota is
# not a blip: retrying 30 s later -- ten instruments per range, every dashboard
# load, every 5 min poll -- is what keeps the block alive.  The first 429 closes
# the gate for that endpoint (quotes and series are gated separately, so a
# throttled chart endpoint does not freeze the prices): a load during the
# cooldown serves the cached values immediately instead of spending the request
# deadline on requests that cannot succeed.
#
# The floor is fixed, not tunable: a pause shorter than 15 min lands inside the
# window the 429 was about to reopen, and a client that keeps retrying is what
# escalates a 429 into a longer 403, so `MARKETS_RATE_LIMIT_COOLDOWN` can only
# make the *first* pause longer than the default.
MIN_RATE_LIMIT_COOLDOWN = 900.0
RATE_LIMIT_COOLDOWN = max(
    MIN_RATE_LIMIT_COOLDOWN, _env_float("MARKETS_RATE_LIMIT_COOLDOWN", 900.0, 30.0)
)
# Consecutive cooldowns double (a quota still closed after the first window
# needs a longer pause), capped here so a stuck upstream never parks the
# dashboard for a whole day.
RATE_LIMIT_MAX_COOLDOWN = max(
    RATE_LIMIT_COOLDOWN,
    _env_float("MARKETS_RATE_LIMIT_MAX_COOLDOWN", 4 * 3600.0, 60.0),
)
# Up to this fraction extra on every cooldown, so two clients (a phone that came
# back on the LAN, a restarted container) do not probe a cleared quota in
# lockstep.  It is only ever added: a random *shortening* would undercut the
# floor above.
RATE_LIMIT_JITTER = _env_float("MARKETS_RATE_LIMIT_JITTER", 0.1, 0.0)
# A 429 that survives `CLOSED_AFTER_BLOCKS` cooldowns in a row is not a busy
# endpoint, it is a *closed* one: Onvista answers its `simple_chart_history`
# family with that 429 to every anonymous caller -- same body for a browser UA,
# for every entity type and every range, and from three independent networks
# (including `r.jina.ai`, i.e. not this egress) on 2026-12-06 and again on
# 2026-12-08, while `quote` and `performance_values` keep answering 200.  Waiting
# cannot lift that, so probing every 4 h only spends requests and log lines on an
# endpoint that will not answer.  Past the streak the gate switches to this long
# window instead: one probe a week is the cheapest schedule that still notices the
# day the vendor reopens the endpoint, and everything else (price cards, the
# recorded samples, the anchor backfill) keeps running through the other scopes.
# `MARKETS_CLOSED_AFTER_BLOCKS=0` disables the escalation.
CLOSED_AFTER_BLOCKS = _env_int("MARKETS_CLOSED_AFTER_BLOCKS", 3, 0)
CLOSED_COOLDOWN = max(
    RATE_LIMIT_MAX_COOLDOWN,
    _env_float("MARKETS_CLOSED_COOLDOWN", 7 * 86400.0, 0.0),
)
# An HTTP 403 is not "this endpoint is busy" (that is the 429) but "this client
# is refused", so it stops every endpoint for an hour instead of one for 15 min.
FORBIDDEN_COOLDOWN = max(
    MIN_RATE_LIMIT_COOLDOWN, _env_float("MARKETS_FORBIDDEN_COOLDOWN", 3600.0, 60.0)
)
FORBIDDEN_MAX_COOLDOWN = max(
    FORBIDDEN_COOLDOWN,
    _env_float("MARKETS_FORBIDDEN_MAX_COOLDOWN", 8 * 3600.0, 60.0),
)
# A reopened quota is not an invitation to resume the full fan-out: for
# RATE_LIMIT_RECOVERY seconds after a block, request starts are spaced
# RATE_LIMIT_SLOWDOWN times wider than steady state.
RATE_LIMIT_SLOWDOWN = _env_float("MARKETS_RATE_LIMIT_SLOWDOWN", 4.0, 1.0)
RATE_LIMIT_RECOVERY = _env_float("MARKETS_RATE_LIMIT_RECOVERY", 600.0, 0.0)
# `Cache-Control: max-age` on a successful response is the upstream saying "this
# body stays valid for N seconds", so it raises our own TTL for that scope (never
# lowers it) up to this cap.  `0` disables honouring it.
UPSTREAM_MAX_AGE_CAP = _env_float("MARKETS_UPSTREAM_MAX_AGE_CAP", 1800.0, 0.0)
# One retry for a network blip or a 5xx, spaced exponentially from here (with
# jitter) instead of a fixed 0.6 s.
TRANSIENT_BACKOFF = _env_float("MARKETS_TRANSIENT_BACKOFF", 1.0, 0.0)
DEFAULT_RANGE = "1m"

# Onvista's own range codes.  The public keys are what the UI sends; keeping the
# two apart means a UI change cannot silently request a different upstream range.
#
# The TTLs are deliberately long: simple_chart_history returns daily (or weekly)
# points, so a five minute refresh of a chart buys nothing but quota.  The price
# cards carry the intraday freshness (QUOTE_TTL, a different endpoint); a chart
# that is 15 min old at its right edge is fine, ten extra requests every five
# minutes per open dashboard is what closed the quota in the first place.
RANGES: dict[str, dict[str, Any]] = {
    "1w": {"label": "1W", "upstream": "W1", "ttl": 900, "seconds": 7 * 86400},
    "1m": {"label": "1M", "upstream": "M1", "ttl": 900, "seconds": 28 * 86400},
    "3m": {"label": "3M", "upstream": "M3", "ttl": 1800, "seconds": 91 * 86400},
    "6m": {"label": "6M", "upstream": "M6", "ttl": 1800, "seconds": 182 * 86400},
    "1y": {"label": "1Y", "upstream": "Y1", "ttl": 1800, "seconds": 365 * 86400},
    "5y": {"label": "5Y", "upstream": "Y5", "ttl": 3600, "seconds": 1826 * 86400},
    # `seconds` is the window used to pick the samples recorded here (see
    # HistoryStore); MAX has none, so it means "every sample we have".
    "max": {"label": "MAX", "upstream": "MAX", "ttl": 3600, "seconds": None},
}

ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
ENTITY_TYPE_RE = re.compile(r"^[A-Z][A-Z0-9_]{0,31}$")
ENTITY_VALUE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$")
# A beancount commodity name as it appears in `price` directives (MSCIG, VEU, ...).
LEDGER_SYMBOL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$")
# A ticker as the daily backfill quotes it: ^GSPC, BZ=F, EURUSD=X, BTC-EUR.
DAILY_SYMBOL_RE = re.compile(r"^[A-Za-z0-9^][A-Za-z0-9^=._-]{0,31}$")
# The per-instrument documents HistoryStore keeps beside the sample logs.
DOCUMENT_KINDS = ("anchors", "daily")


class ConfigError(Exception):
    """Raised when instruments.json cannot be used."""


class UpstreamError(Exception):
    """Raised when Onvista returns an unusable response."""

    def __init__(self, message: str, status: int | None = None) -> None:
        super().__init__(message)
        self.status = status


@dataclass(frozen=True)
class DailySeries:
    """One upstream daily series plus the arithmetic that keeps its unit honest.

    ``invert`` turns EUR/USD into USD/EUR -- the ``usdeur`` card is EUR per 1
    USD, one over Yahoo's ``EURUSD=X`` -- and ``divide_by`` divides by another
    symbol's series: ``gold_eur`` is ``GC=F`` (USD per ounce) over ``EURUSD=X``
    (USD per euro), which is the same quantity in the unit the card prints.
    Neither is cosmetic: a series in the wrong currency would draw a jump at the
    point where it meets the live quote.
    """

    symbol: str
    invert: bool = False
    divide_by: str = ""

    def symbols(self) -> tuple[str, ...]:
        """Every upstream symbol this series needs (primary first)."""

        return (self.symbol,) if not self.divide_by else (self.symbol, self.divide_by)

    def key(self) -> str:
        """Stable stamp, written into the stored document and re-checked on read.

        Editing ``instruments.json`` (a different symbol, or dropping the
        conversion) must not blend two different quantities into one line, so a
        document fetched for another stamp is ignored rather than merged.
        """

        key = self.symbol
        if self.divide_by:
            key += "/" + self.divide_by
        if self.invert:
            key += "!invert"
        return key


@dataclass(frozen=True)
class Instrument:
    id: str
    label: str
    name: str
    entity_type: str
    entity_value: str
    # Beancount commodity whose daily series lives in the ledger next door (see
    # LEDGER_FILE); empty for the instruments nobody keeps a price series for.
    ledger_symbol: str = ""
    # Upstream daily series for the instruments the ledger does not cover (see
    # DailySeries / DAILY_*); None for the funds, whose NAV history price-fetcher
    # already writes.
    daily: "DailySeries | None" = None
    isin: str = ""
    badge: str = ""
    currency: str = ""
    unit_label: str = ""
    decimals: int = 2
    hint: str = ""


@dataclass(frozen=True)
class Tab:
    id: str
    label: str
    instruments: tuple[str, ...] = field(default_factory=tuple)
def _require_text(value: Any, what: str, *, allow_empty: bool = False) -> str:
    if not isinstance(value, str):
        raise ConfigError(f"{what} must be a string")
    text = value.strip()
    if not text and not allow_empty:
        raise ConfigError(f"{what} must not be empty")
    return text


def _load_daily_series(raw: Any, key: str) -> "DailySeries | None":
    """Validate one instrument's ``daily`` block (see DailySeries)."""

    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise ConfigError(f"instruments.{key}.daily must be an object")
    symbol = _require_text(raw.get("symbol"), f"instruments.{key}.daily.symbol")
    if not DAILY_SYMBOL_RE.match(symbol):
        raise ConfigError(f"instruments.{key}.daily.symbol is not a ticker")
    reference = _require_text(
        raw.get("divide_by", ""), f"instruments.{key}.daily.divide_by", allow_empty=True
    )
    if reference and not DAILY_SYMBOL_RE.match(reference):
        raise ConfigError(f"instruments.{key}.daily.divide_by is not a ticker")
    invert = raw.get("invert", False)
    if not isinstance(invert, bool):
        raise ConfigError(f"instruments.{key}.daily.invert must be true or false")
    if invert and reference:
        # "invert this and also divide by that" has two readings and no
        # instrument needs it; refuse instead of guessing.
        raise ConfigError(
            f"instruments.{key}.daily cannot set invert and divide_by together"
        )
    return DailySeries(symbol=symbol, invert=invert, divide_by=reference)


def load_config(path: Path) -> DashboardConfig:
    """Load and validate instruments.json.

    The table is small and hand-maintained, so validation is strict: a typo in
    an entity type or an unknown instrument id should fail at startup, not
    produce a card that silently stays empty forever.
    """

    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise ConfigError(f"cannot read {path}: {exc}") from exc
    try:
        document = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ConfigError(f"{path} is not valid JSON: {exc}") from exc
    if not isinstance(document, dict):
        raise ConfigError(f"{path} must contain a JSON object")

    raw_instruments = document.get("instruments")
    if not isinstance(raw_instruments, dict) or not raw_instruments:
        raise ConfigError("instruments must be a non-empty object")

    instruments: dict[str, Instrument] = {}
    for key, entry in raw_instruments.items():
        if not isinstance(key, str) or not ID_RE.match(key):
            raise ConfigError(f"invalid instrument id {key!r}")
        if not isinstance(entry, dict):
            raise ConfigError(f"instrument {key!r} must be an object")
        label = _require_text(entry.get("label"), f"instruments.{key}.label")
        entity_type = _require_text(
            entry.get("entity_type"), f"instruments.{key}.entity_type"
        )
        if not ENTITY_TYPE_RE.match(entity_type):
            raise ConfigError(f"instruments.{key}.entity_type is not a valid type")
        entity_value = _require_text(
            entry.get("entity_value"), f"instruments.{key}.entity_value"
        )
        if not ENTITY_VALUE_RE.match(entity_value):
            raise ConfigError(f"instruments.{key}.entity_value is not URL-safe")
        ledger_symbol = _require_text(
            entry.get("ledger", ""), f"instruments.{key}.ledger", allow_empty=True
        )
        if ledger_symbol and not LEDGER_SYMBOL_RE.match(ledger_symbol):
            raise ConfigError(
                f"instruments.{key}.ledger must be a beancount commodity name"
            )
        daily = _load_daily_series(entry.get("daily"), key)
        decimals = entry.get("decimals", 2)
        if not isinstance(decimals, int) or isinstance(decimals, bool):
            raise ConfigError(f"instruments.{key}.decimals must be an integer")
        if not 0 <= decimals <= 8:
            raise ConfigError(f"instruments.{key}.decimals must be between 0 and 8")
        instruments[key] = Instrument(
            id=key,
            label=label,
            name=_require_text(
                entry.get("name", label), f"instruments.{key}.name", allow_empty=True
            ),
            entity_type=entity_type,
            entity_value=entity_value,
            ledger_symbol=ledger_symbol,
            daily=daily,
            isin=_require_text(
                entry.get("isin", ""), f"instruments.{key}.isin", allow_empty=True
            ),
            badge=_require_text(
                entry.get("badge", ""), f"instruments.{key}.badge", allow_empty=True
            ),
            currency=_require_text(
                entry.get("currency", ""),
                f"instruments.{key}.currency",
                allow_empty=True,
            ).upper(),
            unit_label=_require_text(
                entry.get("unit_label", ""),
                f"instruments.{key}.unit_label",
                allow_empty=True,
            ),
            decimals=decimals,
            hint=_require_text(
                entry.get("hint", ""), f"instruments.{key}.hint", allow_empty=True
            ),
        )

    raw_tabs = document.get("tabs")
    if not isinstance(raw_tabs, list) or not raw_tabs:
        raise ConfigError("tabs must be a non-empty array")

    tabs: list[Tab] = []
    seen_tabs: set[str] = set()
    seen_instruments: set[str] = set()
    for index, entry in enumerate(raw_tabs):
        if not isinstance(entry, dict):
            raise ConfigError(f"tabs[{index}] must be an object")
        tab_id = _require_text(entry.get("id"), f"tabs[{index}].id")
        if not ID_RE.match(tab_id):
            raise ConfigError(f"tabs[{index}].id is not a valid id")
        if tab_id in seen_tabs:
            raise ConfigError(f"duplicate tab id {tab_id!r}")
        seen_tabs.add(tab_id)
        label = _require_text(entry.get("label"), f"tabs[{index}].label")
        ids = entry.get("instruments")
        if not isinstance(ids, list) or not ids:
            raise ConfigError(f"tabs[{index}].instruments must be a non-empty array")
        resolved: list[str] = []
        for item in ids:
            if not isinstance(item, str):
                raise ConfigError(f"tabs[{index}].instruments entries must be strings")
            if item not in instruments:
                raise ConfigError(f"tabs[{index}] references unknown instrument {item!r}")
            if item in seen_instruments:
                raise ConfigError(f"instrument {item!r} is listed in more than one tab")
            seen_instruments.add(item)
            resolved.append(item)
        tabs.append(Tab(id=tab_id, label=label, instruments=tuple(resolved)))

    missing = set(instruments) - seen_instruments
    if missing:
        raise ConfigError(
            "instrument(s) not reachable from any tab: " + ", ".join(sorted(missing))
        )

    return DashboardConfig(tabs=tuple(tabs), instruments=instruments)



@dataclass(frozen=True)
class DashboardConfig:
    tabs: tuple[Tab, ...]
    instruments: Mapping[str, Instrument]

def _as_float(value: Any) -> float | None:
    """Return a finite float or None (bools are not numbers here)."""

    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        number = float(value)
    elif isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            number = float(text)
        except ValueError:
            return None
    else:
        return None
    return number if math.isfinite(number) else None


def parse_time(value: Any) -> int | None:
    """Convert Onvista's timestamps (epoch ms, epoch s or ISO 8601) to epoch ms."""

    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        if not math.isfinite(value) or value == 0:
            return None
        magnitude = abs(value)
        if magnitude >= 1e11:  # milliseconds (also negative, e.g. 1928)
            return int(value)
        if magnitude >= 1e9:  # seconds
            return int(value * 1000)
        return None
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        if re.fullmatch(r"-?\d{9,13}", text):
            return parse_time(int(text))
        try:
            parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
        except (ValueError, OverflowError):
            return None
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        try:
            return int(parsed.timestamp() * 1000)
        except (OverflowError, OSError, ValueError):
            return None
    return None


def parse_series(payload: Any) -> tuple[list[list[float]], dict[str, str]]:
    """Turn a simple_chart_history payload into sorted ``[[epoch_ms, value], ...]``."""

    if not isinstance(payload, dict):
        raise UpstreamError("history payload is not an object")
    stamps = payload.get("datetimeTick")
    values = payload.get("tick")
    if not isinstance(stamps, list) or not isinstance(values, list):
        raise UpstreamError("history payload has no datetimeTick/tick arrays")

    deduped: dict[int, float] = {}
    for raw_ts, raw_value in zip(stamps, values):
        timestamp = parse_time(raw_ts)
        number = _as_float(raw_value)
        if timestamp is None or number is None:
            continue
        deduped[timestamp] = number

    points = [[timestamp, deduped[timestamp]] for timestamp in sorted(deduped)]
    meta = {
        "currency": str(payload.get("isoCurrency") or ""),
        "unit": str(payload.get("displayUnit") or ""),
        "unit_type": str(payload.get("unitType") or ""),
    }
    return points, meta


def parse_anchors(payload: Any) -> list[list[float]]:
    """Dated prices out of a ``performance_values`` payload, oldest first.

    That endpoint answers with one price per fixed offset instead of a series
    (``lastPriceW1`` is the value one week ago), which is exactly what a backfill
    needs.  A field that is missing or blank -- the funds launched in 2025, so
    their Y3..Y10 come back as ``""`` -- and a non-positive price are dropped: a
    ``0`` would draw a crash to the floor.
    """

    if not isinstance(payload, dict):
        raise UpstreamError("performance_values payload is not an object")
    picked: dict[int, float] = {}
    for date_field, price_field in ANCHOR_FIELDS:
        timestamp = parse_time(payload.get(date_field))
        number = _as_float(payload.get(price_field))
        if timestamp is None or number is None or number <= 0.0:
            continue
        picked[timestamp] = number
    return [[timestamp, picked[timestamp]] for timestamp in sorted(picked)]


LEDGER_LINE_RE = re.compile(
    r"^(?P<date>\d{4}-\d{2}-\d{2})\s+price\s+"
    r"(?P<symbol>[A-Za-z0-9][A-Za-z0-9._-]{0,31})\s+"
    r"(?P<value>[-+]?[0-9][0-9.]*(?:[eE][-+]?[0-9]+)?)\s*"
    r"(?P<currency>[A-Z][A-Z0-9_]{0,11})?\s*$"
)


def parse_ledger_line(line: str) -> tuple[str, int, float] | None:
    """``(symbol, epoch_ms, value)`` from one beancount ``price`` directive.

    ``pricehist`` writes ``2026-12-04 price MSCIG 12.391 EUR`` -- one line per
    trading day and commodity -- so the ledger next door already holds the funds'
    daily NAV series.  The date is taken as midnight UTC: a NAV is published for a
    day, not at an instant, and the cards only need it ordered against the other
    points.  Anything unparseable, a commented line or a non-positive price is
    skipped rather than raised on: this file is also a personal ledger, and one
    odd directive must not blank a chart.
    """

    match = LEDGER_LINE_RE.match(line.strip())
    if match is None:
        return None
    try:
        day = datetime.strptime(match.group("date"), "%Y-%m-%d").replace(
            tzinfo=timezone.utc
        )
    except ValueError:
        return None
    value = _as_float(match.group("value"))
    if value is None or value <= 0.0:
        return None
    return match.group("symbol"), int(day.timestamp() * 1000), value


class LedgerSeries:
    """Read-only view of the price directives in ``LEDGER_FILE``.

    One ``price`` line per trading day and commodity, so this is the densest
    history the dashboard has for the portfolio funds while Onvista keeps its
    chart endpoint shut.  The parse is cached on ``(mtime_ns, size)``: the file is
    rewritten daily by price-fetcher, and every dashboard load asks for it.
    """

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._key: tuple[int, int] | None = None
        self._symbols: dict[str, list[list[float]]] = {}
        # Why the last read produced nothing, surfaced in ``stats()``.  The
        # container runs as uid 10001 while price-fetcher writes the file as uid
        # 1000, so an owner-only mode (``mktemp``'s 0600, which the writer used to
        # preserve) made the file unreadable here -- indistinguishable from a
        # missing one, and the dashboard silently dropped to Onvista's anchors
        # with no reason anywhere (2026-12-08).  ``None`` means "read fine".
        self._error: str | None = None

    def _reset(self, error: str | None = None) -> dict[str, list[list[float]]]:
        with self._lock:
            self._key = None
            self._symbols = {}
            self._error = error
        return {}

    def _load(self) -> dict[str, list[list[float]]]:
        try:
            info = self.path.stat()
        except FileNotFoundError:
            # A fresh clone has no ledger until price-fetcher's first run, and
            # that is not a failure worth reporting.
            return self._reset()
        except OSError as exc:
            LOG.warning("could not stat ledger %s: %s", self.path, exc)
            return self._reset(f"cannot stat {self.path}: {exc}")
        if not info.st_size:
            return self._reset()
        key = (info.st_mtime_ns, info.st_size)
        with self._lock:
            if self._key == key:
                return self._symbols
        table: dict[str, dict[int, float]] = {}
        try:
            with self.path.open("r", encoding="utf-8", errors="replace") as handle:
                for line in handle:
                    entry = parse_ledger_line(line)
                    if entry is None:
                        continue
                    symbol, timestamp, value = entry
                    table.setdefault(symbol, {})[timestamp] = value
        except OSError as exc:
            LOG.warning("could not read ledger %s: %s", self.path, exc)
            return self._reset(f"cannot read {self.path}: {exc}")
        symbols = {
            symbol: [[stamp, values[stamp]] for stamp in sorted(values)]
            for symbol, values in table.items()
        }
        with self._lock:
            self._key = key
            self._symbols = symbols
            self._error = None
        return symbols

    def points(self, symbol: str, since_ms: int | None = None) -> list[list[float]]:
        """Price directives for one commodity, oldest first."""

        if not symbol:
            return []
        series = self._load().get(symbol, [])
        if since_ms is None:
            return [list(point) for point in series]
        return [list(point) for point in series if point[0] >= since_ms]

    def stats(self) -> dict[str, Any]:
        """What the ledger contributes, for /api/healthz and the payload."""

        symbols = self._load()
        stamps = [point[0] for series in symbols.values() for point in series]
        return {
            "path": str(self.path),
            "available": bool(symbols),
            "error": self._error,
            "symbols": sorted(symbols),
            "instruments": len(symbols),
            "points": len(stamps),
            "stored_since": iso_utc(min(stamps)) if stamps else None,
            "latest": iso_utc(max(stamps)) if stamps else None,
        }


def window_stats(points: Iterable[Iterable[float]]) -> dict[str, Any] | None:
    """First/last/absolute/percent change for a (possibly merged) series."""

    series = [[int(point[0]), float(point[1])] for point in points]
    if len(series) < 2:
        return None
    first_ts, first = series[0]
    last_ts, last = series[-1]
    change = last - first
    change_pct = (last / first - 1.0) * 100.0 if first else None
    return {
        "first": first,
        "last": last,
        "change": change,
        "change_pct": change_pct,
        "first_ts": first_ts,
        "last_ts": last_ts,
        "count": len(series),
    }


def merge_quote(
    points: Iterable[Iterable[float]], quote: Mapping[str, Any]
) -> list[list[float]]:
    """Append/replace the live quote in a history series when it is the newest point."""

    merged = [[int(point[0]), float(point[1])] for point in points]
    last = _as_float(quote.get("last"))
    timestamp = parse_time(quote.get("ts"))
    if last is None or timestamp is None:
        return merged
    if not merged:
        return [[timestamp, last]]
    if timestamp > merged[-1][0]:
        merged.append([timestamp, last])
    elif timestamp == merged[-1][0]:
        merged[-1][1] = last
    return merged


def normalise_points(points: Any) -> list[list[float]]:
    """``[[ts, value], ...]`` of any timestamp flavour, sorted and deduped."""

    if not isinstance(points, list):
        return []
    deduped: dict[int, float] = {}
    for point in points:
        if not isinstance(point, (list, tuple)) or len(point) < 2:
            continue
        timestamp = parse_time(point[0])
        number = _as_float(point[1])
        if timestamp is None or number is None:
            continue
        deduped[timestamp] = number
    return [[timestamp, deduped[timestamp]] for timestamp in sorted(deduped)]


def merge_samples(
    points: Iterable[Iterable[float]], samples: Iterable[Iterable[float]]
) -> list[list[float]]:
    """Union of an upstream series and the samples recorded here.

    The samples win on a shared timestamp: they are the value this service
    actually observed, which is also what the card shows as "last".  Upstream
    points keep the older part of the line that was recorded before this
    deployment existed.
    """

    merged: dict[int, float] = {}
    for point in points:
        merged[int(point[0])] = float(point[1])
    for point in samples:
        merged[int(point[0])] = float(point[1])
    return [[stamp, merged[stamp]] for stamp in sorted(merged)]


def chart_source(
    *,
    upstream: int,
    samples: int,
    anchors: int,
    stale: bool,
    ledger: int = 0,
    daily: int = 0,
) -> str:
    """Name the inputs a card's line is actually drawn from.

    Onvista's own series wins whenever it is fresh -- it is denser and
    authoritative.  Otherwise the line is built from what this deployment does
    have: the samples recorded here, the fund NAV history in the ledger next door
    (``prices.bean``), the daily series backfilled from the market data upstream
    (see DAILY_*) and the dated anchors backfilled from ``performance_values``.
    The name lists exactly the parts that contributed, because a card must not
    call a ledger backfill "local history": those are different (and differently
    strong) claims about where the numbers came from.
    """

    if upstream >= 2 and not stale:
        return "upstream"
    parts: list[str] = []
    if samples >= 2:
        parts.append("local")
    if ledger >= 2:
        parts.append("ledger")
    if daily >= 2:
        parts.append("daily")
    # One anchor plus any other point already draws a line between two dates.
    if anchors >= 1 and samples + ledger + daily + anchors >= 2:
        parts.append("anchors")
    return "+".join(parts) if parts else "none"


def quote_from_payload(payload: Any, instrument: Instrument) -> dict[str, Any]:
    """Normalise the /quote response; the card must not depend on series shape."""

    if not isinstance(payload, dict):
        raise UpstreamError("quote payload is not an object")
    last = _as_float(payload.get("last"))
    if last is None:
        raise UpstreamError("quote payload has no usable last price")
    previous = _as_float(payload.get("previousLast"))
    change = _as_float(payload.get("performance"))
    change_pct = _as_float(payload.get("performancePct"))
    if change is None and previous is not None:
        change = last - previous
    if change_pct is None and previous not in (None, 0):
        change_pct = (last / previous - 1.0) * 100.0
    return {
        "id": instrument.id,
        "last": last,
        "previous": previous,
        "change": change,
        "change_pct": change_pct,
        "ts": parse_time(payload.get("datetimeLast")),
        "currency": str(payload.get("isoCurrency") or instrument.currency),
        "unit": str(payload.get("displayUnit") or instrument.unit_label),
        "fetched_at": now_ms(),
        "stale": False,
    }


def now_ms() -> int:
    return int(time.time() * 1000)


def iso_utc(timestamp_ms: int | None) -> str | None:
    if timestamp_ms is None:
        return None
    try:
        return datetime.fromtimestamp(timestamp_ms / 1000.0, tz=timezone.utc).isoformat(
            timespec="seconds"
        )
    except (OverflowError, OSError, ValueError):
        return None


def prefer_ipv4() -> None:
    """Sort DNS answers so IPv4 is tried first.

    One earlier upstream (Yahoo) answered 429 only over IPv6, and this host has
    working dual-stack connectivity, so a v6-first resolution hid the problem.
    The Onvista endpoints are v4-reachable; preferring A records keeps the
    behaviour deterministic.  An explicit AF_INET6 request is left alone.
    """

    original = socket.getaddrinfo

    def ipv4_first(
        host: str,
        port: Any,
        family: int = 0,
        type: int = 0,
        proto: int = 0,
        flags: int = 0,
    ) -> list[Any]:
        answers = original(host, port, family, type, proto, flags)
        if family in (0, socket.AF_UNSPEC):
            answers = sorted(
                answers, key=lambda info: 0 if info[0] == socket.AF_INET else 1
            )
        return answers

    socket.getaddrinfo = ipv4_first  # type: ignore[assignment]
    LOG.info("DNS answers will prefer IPv4")


class RateLimiter:
    """Space out request starts without serialising the transfers themselves."""

    def __init__(self, interval: float) -> None:
        self.interval = max(0.0, interval)
        self._lock = threading.Lock()
        self._next_start = 0.0

    def wait(self, factor: float = 1.0) -> None:
        """Claim the next start slot, ``factor`` times the steady-state spacing.

        The multiplier is how the recovery slowdown reaches the wire (see
        ``UpstreamGates.pace_factor``); it can only widen the gap, never close
        it, so a caller cannot accidentally speed the client up.
        """

        if self.interval <= 0:
            return
        spacing = self.interval * max(1.0, factor)
        with self._lock:
            now = time.monotonic()
            delay = max(0.0, self._next_start - now)
            self._next_start = max(now, self._next_start) + spacing
        if delay:
            time.sleep(delay)


_RATE_LIMITER = RateLimiter(UPSTREAM_MIN_INTERVAL)


def _format_duration(seconds: float) -> str:
    """Compact human form for a cooldown (``45s``, ``13m``, ``1.2h``, ``7.0d``)."""

    seconds = max(0.0, seconds)
    if seconds < 60:
        return f"{seconds:.0f}s"
    if seconds < 3600:
        return f"{seconds / 60.0:.0f}m"
    if seconds < 86400:
        return f"{seconds / 3600.0:.1f}h"
    return f"{seconds / 86400.0:.1f}d"


def cooldown_message(remaining: float, status: int = 429, *, closed: bool = False) -> str:
    """The error text for a closed gate (kept in one place, for the UI)."""

    if status == HTTPStatus.FORBIDDEN:
        reason = "upstream refused this client"
    elif status == HTTPStatus.TOO_MANY_REQUESTS:
        reason = "upstream rate limit"
    else:
        reason = "upstream asked us to wait"
    if closed:
        # Do not promise a retry that cannot succeed: the endpoint answered 429 to
        # every anonymous client, so the next probe is a courtesy check, not an
        # attempt that is expected to work.
        return (
            f"HTTP {int(status)} ({reason}; endpoint looks closed to anonymous "
            f"clients, next probe in {_format_duration(remaining)})"
        )
    return f"HTTP {int(status)} ({reason}; retrying in {_format_duration(remaining)})"


class RateLimitGate:
    """Circuit breaker for an upstream endpoint that answers HTTP 429.

    A single 429 means every other worker in the fan-out is about to get one
    too, and so is every later dashboard load.  The first 429 therefore closes
    the gate for all of them: requests fail fast (the cached values are served
    in milliseconds instead of after the request deadline) and the snapshot
    retry delays are stretched to the cooldown, so a closed quota stops being
    hammered from inside this process.

    Consecutive blocks escalate -- a quota still closed when the window expires
    needs a longer pause -- while any successful response resets the streak.  The
    gate also remembers when the first success after a block arrived, so the
    caller can keep spacing requests wider for a while (``recovered_within``)
    instead of resuming the full fan-out the instant the window opens.

    Past ``closed_after`` blocks in a row the gate stops treating the endpoint as
    busy and switches to ``closed_cooldown`` (a week by default) instead of the
    ordinary cap: an endpoint that answers 429 to everybody stays that way until
    the vendor reopens it, and probing every few hours cannot change it.
    """

    def __init__(
        self,
        cooldown: float,
        max_cooldown: float,
        jitter: float = 0.0,
        rng: Callable[[], float] | None = None,
        status: int = int(HTTPStatus.TOO_MANY_REQUESTS),
        *,
        closed_after: int = 0,
        closed_cooldown: float = 0.0,
    ) -> None:
        self.cooldown = max(0.0, cooldown)
        self.max_cooldown = max(self.cooldown, max_cooldown)
        self.jitter = min(1.0, max(0.0, jitter))
        self.status = int(status)
        self.closed_after = max(0, int(closed_after))
        # Never shorter than the ordinary cap: this is the long pause for an
        # endpoint that is not coming back on its own, so a smaller configured
        # value must not turn it into a *shorter* wait than the transient one.
        self.closed_cooldown = max(self.max_cooldown, float(closed_cooldown))
        self._rng = rng or random.random
        self._lock = threading.Lock()
        self._until = 0.0
        self._streak = 0
        self._closed = False
        self._recovered_at = 0.0

    def remaining(self) -> float:
        """Seconds left in the current cooldown (0 when the gate is open)."""

        with self._lock:
            return max(0.0, self._until - time.monotonic())

    @property
    def closed(self) -> bool:
        """True while the pause in force is the long "endpoint is closed" one."""

        with self._lock:
            return self._closed and self._until > time.monotonic()

    def state(self) -> dict[str, Any]:
        """Snapshot for /api/healthz (no internals that cannot be shown)."""

        remaining = self.remaining()
        with self._lock:
            streak = self._streak
            closed = self._closed and self._until > time.monotonic()
        return {
            "status": self.status,
            "rate_limited": remaining > 0,
            "retry_in_seconds": round(remaining, 1),
            "cooldown_seconds": self.cooldown,
            "consecutive_blocks": streak,
            # A closed endpoint is not a throttle: the UI words it "cannot be
            # cleared from here" and the retry window is measured in days.
            "closed": closed,
            "closed_cooldown_seconds": (
                self.closed_cooldown if closed else 0.0
            ),
        }

    @staticmethod
    def message(remaining: float, closed: bool = False) -> str:
        """The error text for a closed 429 gate (kept in one place, for the UI)."""

        return cooldown_message(
            remaining, int(HTTPStatus.TOO_MANY_REQUESTS), closed=closed
        )

    def check(self) -> None:
        """Fail fast while cooling down; costs no upstream request."""

        remaining = self.remaining()
        if remaining > 0:
            raise UpstreamError(
                cooldown_message(remaining, self.status, closed=self.closed),
                self.status,
            )

    def block(self, retry_after: float | None = None) -> float:
        """Open the cooldown; returns the applied delay (0 if already closed).

        ``retry_after`` is the upstream's own ``Retry-After`` in seconds, when it
        sent one: it is a floor, never a shortening of our own cooldown.
        """

        with self._lock:
            now = time.monotonic()
            if now < self._until:
                # Another worker (same burst) already opened this window; do not
                # escalate for it, that is one rate limit, not ten.
                return 0.0
            base = max(self.cooldown, max(0.0, float(retry_after or 0.0)))
            self._streak += 1
            factor = 1.0 + self.jitter * self._rng() if self.jitter else 1.0
            # Exponential while it still looks transient, then the long window:
            # growing into the cap forever is what kept probing a closed endpoint
            # six times a day.
            self._closed = bool(
                self.closed_after and self._streak >= self.closed_after
            )
            if self._closed:
                delay = self.closed_cooldown * factor
            else:
                delay = min(base * (2 ** (self._streak - 1)) * factor, self.max_cooldown)
            self._until = now + delay
            closed = self._closed
        LOG.warning(
            "upstream %s; %spausing upstream requests for %s",
            self.label,
            "endpoint looks closed, " if closed else "",
            _format_duration(delay),
        )
        return delay

    @property
    def label(self) -> str:
        """How the pause reads in a log line (429 is the usual case)."""

        if self.status == HTTPStatus.TOO_MANY_REQUESTS:
            return "rate limited (429)"
        return f"refused the request ({self.status})"

    def note_success(self) -> None:
        """A real response came back, so the quota is open again."""

        with self._lock:
            if self._streak:
                # The first success after a block marks the recovery window: the
                # caller spaces the next requests wider instead of immediately
                # refilling the fan-out.
                self._recovered_at = time.monotonic()
            self._streak = 0
            # A response also proves a "closed" endpoint was reopened, so the long
            # window is over: the next 429 starts the streak from scratch.
            self._closed = False

    def recovered_within(self, seconds: float) -> bool:
        """True while the first success after a block is less than ``seconds`` old."""

        if seconds <= 0:
            return False
        with self._lock:
            recovered_at = self._recovered_at
        return recovered_at > 0 and time.monotonic() - recovered_at < seconds

    def reset(self) -> None:
        """Drop the cooldown (tests, and operators via a restart)."""

        with self._lock:
            self._until = 0.0
            self._streak = 0
            self._closed = False
            self._recovered_at = 0.0


class UpstreamGates:
    """The per-scope rate-limit gates, plus the host-wide refusal gate.

    Scoped on purpose: Onvista throttles the chart-history endpoint while the
    quote endpoint keeps answering (that was the 2026-12 incident), and freezing
    the prices for 15 min because the *charts* are throttled would be a
    regression.  Each scope only pauses the requests that actually got the 429.

    An HTTP 403 is a different signal -- "this client is refused", not "this
    endpoint is busy" -- so it closes a host gate that stops every scope for an
    hour: that is the shape the 2026 incident was warned about, where retrying
    through a 429 escalates into a much longer block.
    """

    def __init__(
        self,
        scopes: Iterable[str],
        cooldown: float,
        max_cooldown: float,
        *,
        jitter: float = 0.0,
        rng: Callable[[], float] | None = None,
        forbidden_cooldown: float | None = None,
        forbidden_max_cooldown: float | None = None,
        slowdown: float = 1.0,
        recovery: float = 0.0,
        closed_after: int = 0,
        closed_cooldown: float = 0.0,
    ) -> None:
        self._gates = {
            scope: RateLimitGate(
                cooldown,
                max_cooldown,
                jitter,
                rng,
                closed_after=closed_after,
                closed_cooldown=closed_cooldown,
            )
            for scope in scopes
        }
        # The host gate deliberately keeps the ordinary cap: a 403 is "this client
        # is refused" and a week of silence after a WAF hiccup would be worse than
        # the extra probe. Only the per-scope gates escalate to "closed".
        self._host = RateLimitGate(
            cooldown if forbidden_cooldown is None else forbidden_cooldown,
            max_cooldown if forbidden_max_cooldown is None else forbidden_max_cooldown,
            jitter,
            rng,
            status=int(HTTPStatus.FORBIDDEN),
        )
        self.slowdown = max(1.0, slowdown)
        self.recovery = max(0.0, recovery)

    def gate(self, scope: str) -> RateLimitGate:
        try:
            return self._gates[scope]
        except KeyError:
            raise ValueError(f"unknown upstream scope {scope!r}") from None

    def check(self, scope: str) -> None:
        """Fail fast when either the host or this scope is paused."""

        self._host.check()
        self.gate(scope).check()

    def block(self, scope: str, retry_after: float | None = None) -> float:
        return self.gate(scope).block(retry_after)

    def block_host(self, retry_after: float | None = None) -> float:
        """Close the host gate: a 403 pauses every scope, not just one."""

        return self._host.block(retry_after)

    def note_success(self, scope: str) -> None:
        # A response proves the client is neither throttled nor refused, so the
        # host gate's streak resets with the scope's.
        self.gate(scope).note_success()
        self._host.note_success()

    def remaining(self, scope: str) -> float:
        return self.gate(scope).remaining()

    def pause_remaining(self, scope: str) -> float:
        """The cooldown that actually applies to ``scope`` (host or its own)."""

        return max(self.gate(scope).remaining(), self._host.remaining())

    def max_remaining(self) -> float:
        return max(
            [gate.remaining() for gate in self._gates.values()]
            + [self._host.remaining()]
        )

    def closed_scopes(self) -> list[str]:
        if self._host.remaining() > 0:
            # Everything is paused, so report every scope rather than an empty
            # list: the UI banner keys off this to explain the blank charts.
            return list(self._gates)
        return [scope for scope, gate in self._gates.items() if gate.remaining() > 0]

    def pause_status(self) -> int | None:
        """The HTTP status behind the current pause (403 = host, 429 = scope)."""

        if self._host.remaining() > 0:
            return int(HTTPStatus.FORBIDDEN)
        if any(gate.remaining() > 0 for gate in self._gates.values()):
            return int(HTTPStatus.TOO_MANY_REQUESTS)
        return None

    def closed(self) -> bool:
        """True while at least one scope sits in its long "endpoint is closed" pause."""

        return self._host.closed or any(gate.closed for gate in self._gates.values())

    def pause_blocks(self) -> int:
        """How many consecutive blocks back the current pause (0 = open).

        One 429 is a busy endpoint and the cooldown is the answer.  A 429 that
        comes back after every cooldown is something else: an endpoint that
        answers *every* client with 429 -- Onvista closed ``simple_chart_history``
        and ``eod_history`` to anonymous clients that way on 2026-12-04 -- stays
        closed until the vendor reopens it, and no amount of local pacing
        changes that.  The count is what lets the UI stop promising a "next
        attempt" that cannot succeed.
        """

        if self._host.remaining() > 0:
            return int(self._host.state()["consecutive_blocks"])
        streaks = [
            int(gate.state()["consecutive_blocks"])
            for gate in self._gates.values()
            if gate.remaining() > 0
        ]
        return max(streaks) if streaks else 0

    def pace_factor(self) -> float:
        """Request-spacing multiplier: >1 for a while after a cooldown.

        Resuming the full fan-out the instant a window expires is what re-arms
        it, so the first requests after a block go out ``slowdown`` times wider
        apart for ``recovery`` seconds (one successful probe opens the throttle).
        """

        if self.slowdown <= 1.0:
            return 1.0
        recovering = self._host.recovered_within(self.recovery) or any(
            gate.recovered_within(self.recovery) for gate in self._gates.values()
        )
        return self.slowdown if recovering else 1.0

    def state(self) -> dict[str, Any]:
        remaining = self.max_remaining()
        return {
            "rate_limited": remaining > 0,
            # "closed" = the pause is the long one (the endpoint answers 429 to
            # everybody), which the UI must not word as "next attempt in N min".
            "closed": self.closed(),
            "retry_in_seconds": round(remaining, 1),
            "scopes": {
                scope: gate.state() for scope, gate in self._gates.items()
            },
            # The 403 gate: separate from the scopes because it pauses all of them.
            "host": self._host.state(),
        }

    def reset(self) -> None:
        for gate in self._gates.values():
            gate.reset()
        self._host.reset()


_UPSTREAM_GATES = UpstreamGates(
    # "quotes"/"series"/"anchors" are Onvista's, "daily" is the market data
    # upstream the dense series backfill reads (see DAILY_*): separate scopes so
    # one host being throttled never freezes the other's cards.
    ("quotes", "series", "anchors", "daily"),
    RATE_LIMIT_COOLDOWN,
    RATE_LIMIT_MAX_COOLDOWN,
    jitter=RATE_LIMIT_JITTER,
    forbidden_cooldown=FORBIDDEN_COOLDOWN,
    forbidden_max_cooldown=FORBIDDEN_MAX_COOLDOWN,
    slowdown=RATE_LIMIT_SLOWDOWN,
    recovery=RATE_LIMIT_RECOVERY,
    closed_after=CLOSED_AFTER_BLOCKS,
    closed_cooldown=CLOSED_COOLDOWN,
)


def _retry_after_seconds(headers: Any) -> float | None:
    """Parse a ``Retry-After`` header (delta-seconds or an HTTP date)."""

    try:
        raw = (headers.get("Retry-After") or "").strip() if headers else ""
    except AttributeError:
        return None
    if not raw:
        return None
    if raw.isdigit():
        return float(raw)
    try:
        deadline = parsedate_to_datetime(raw)
    except (TypeError, ValueError, IndexError):
        return None
    if deadline is None:
        return None
    if deadline.tzinfo is None:
        deadline = deadline.replace(tzinfo=timezone.utc)
    return max(0.0, (deadline - datetime.now(timezone.utc)).total_seconds())


def _cache_max_age(headers: Any) -> float | None:
    """``Cache-Control: max-age`` in seconds, or None when there is none.

    ``no-store``/``no-cache`` win: those responses must not extend anything (the
    429 Onvista sends carries ``no-store``, for instance).  The value is capped
    by ``MARKETS_UPSTREAM_MAX_AGE_CAP`` so a generous upstream header cannot park
    the dashboard on one fetch.
    """

    try:
        raw = (headers.get("Cache-Control") or "").strip() if headers else ""
    except AttributeError:
        return None
    if not raw:
        return None
    directives = [part.strip().lower() for part in raw.split(",") if part.strip()]
    if any(part in ("no-store", "no-cache") for part in directives):
        return None
    for part in directives:
        name, _, value = part.partition("=")
        if name.strip() != "max-age":
            continue
        try:
            seconds = float(value.strip().strip('"'))
        except ValueError:
            return None
        if seconds <= 0:
            return None
        return min(seconds, UPSTREAM_MAX_AGE_CAP) if UPSTREAM_MAX_AGE_CAP > 0 else None
    return None


class CacheHints:
    """Upstream ``Cache-Control: max-age`` per scope, used as a TTL floor.

    Re-fetching bytes the upstream itself declares valid for another half hour is
    pure quota burn, so a successful response may *lengthen* our own snapshot TTL
    for that scope -- never shorten it, and only up to the configured cap.  A
    response without the header clears the hint, so the TTLs go back to their
    configured values as soon as the upstream stops promising freshness.
    """

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._values: dict[str, float] = {}

    def record(self, scope: str, max_age: float | None) -> None:
        with self._lock:
            if max_age is None:
                self._values.pop(scope, None)
            else:
                self._values[scope] = max_age

    def floor(self, scope: str) -> float:
        """The TTL floor the upstream asked for (0 when it asked for nothing)."""

        with self._lock:
            return self._values.get(scope, 0.0)

    def state(self) -> dict[str, float]:
        with self._lock:
            return dict(self._values)

    def reset(self) -> None:
        with self._lock:
            self._values.clear()


_UPSTREAM_CACHE = CacheHints()


def fetch_json(url: str, scope: str, headers: Mapping[str, str] | None = None) -> Any:
    """GET a JSON document from an upstream API with one retry for transient failures.

    ``scope`` names the rate-limit gate ("quotes", "series", "anchors" or
    "daily") so a throttled endpoint only pauses itself.  An HTTP 429 is not
    retried here: it is a quota, not a blip, so it closes that gate instead (and
    any later attempt in the same scope fails fast before the request is made).
    A 403, a 5xx that carries ``Retry-After`` and the cooldown window itself all
    take the same shape: stop, honour the named wait, and never retry into it.

    ``headers`` defaults to the Onvista set; the daily backfill passes
    ``YAHOO_HEADERS`` because that host is a different client (see YAHOO_*).
    """

    request_headers = dict(headers) if headers is not None else {
        "User-Agent": USER_AGENT,
        "Referer": ONVISTA_REFERER,
        "Accept": "application/json, text/plain, */*",
        "Accept-Language": "en-US,en;q=0.9,de;q=0.8",
        "Accept-Encoding": "identity",
        "Connection": "close",
    }
    last_error: UpstreamError | None = None
    for attempt in range(2):
        _UPSTREAM_GATES.check(scope)
        # Starts go out wider apart for a while after a cooldown (see
        # UpstreamGates.pace_factor): refilling the fan-out the instant a window
        # expires is what re-arms it.
        _RATE_LIMITER.wait(_UPSTREAM_GATES.pace_factor())
        # Re-check once the limiter slot is ours: the fan-out runs ten workers at
        # a time, so worker #1's 429 closes the gate while the others are still
        # sitting in the limiter.  Without this second check every cooldown
        # expiry would spend a whole fan-out (ten requests) probing an endpoint
        # that just answered 429 -- exactly the pattern that keeps a quota shut.
        _UPSTREAM_GATES.check(scope)
        request = urllib.request.Request(url, headers=request_headers)

        try:
            with urllib.request.urlopen(request, timeout=UPSTREAM_TIMEOUT) as response:
                status = getattr(response, "status", 200)
                if status != HTTPStatus.OK:
                    raise UpstreamError(f"HTTP {status}", int(status))
                body = response.read(MAX_UPSTREAM_BYTES + 1)
                if len(body) > MAX_UPSTREAM_BYTES:
                    raise UpstreamError("response larger than the configured limit")
                try:
                    document = json.loads(body)
                except (json.JSONDecodeError, UnicodeDecodeError) as exc:
                    raise UpstreamError(f"invalid JSON: {exc}") from exc
                _UPSTREAM_GATES.note_success(scope)
                _UPSTREAM_CACHE.record(scope, _cache_max_age(response.headers))
                return document
        except urllib.error.HTTPError as exc:
            retry_after = _retry_after_seconds(exc.headers)
            if exc.code == HTTPStatus.TOO_MANY_REQUESTS:
                _UPSTREAM_GATES.block(scope, retry_after)
                raise UpstreamError(
                    cooldown_message(
                        _UPSTREAM_GATES.pause_remaining(scope), int(exc.code)
                    ),
                    int(exc.code),
                ) from exc
            if exc.code == HTTPStatus.FORBIDDEN:
                # Not a quota on one endpoint: the client itself is refused, so
                # pause every scope instead of probing the next endpoint.
                _UPSTREAM_GATES.block_host(retry_after)
                raise UpstreamError(
                    cooldown_message(
                        _UPSTREAM_GATES.pause_remaining(scope), int(exc.code)
                    ),
                    int(exc.code),
                ) from exc
            if retry_after and exc.code in (502, 503, 504):
                # The upstream named a wait: treat it like a quota instead of
                # retrying into the window it just asked us to leave.
                _UPSTREAM_GATES.block(scope, retry_after)
                raise UpstreamError(
                    cooldown_message(
                        _UPSTREAM_GATES.pause_remaining(scope), int(exc.code)
                    ),
                    int(exc.code),
                ) from exc
            error = UpstreamError(f"HTTP {exc.code}", int(exc.code))
            if exc.code in (400, 401, 404):
                raise error from exc
            last_error = error
        except (urllib.error.URLError, TimeoutError, socket.timeout, OSError) as exc:
            reason = getattr(exc, "reason", exc)
            last_error = UpstreamError(f"network error: {reason}")
        except UpstreamError:
            raise
        if attempt == 0:
            # Exponential from TRANSIENT_BACKOFF, with jitter so a fan-out that
            # failed together does not retry together.
            time.sleep(
                TRANSIENT_BACKOFF * (2**attempt) * (1.0 + 0.25 * random.random())
            )
    raise last_error or UpstreamError("request failed")


def quote_url(instrument: Instrument) -> str:
    entity_type = urllib.parse.quote(instrument.entity_type, safe="")
    entity_value = urllib.parse.quote(instrument.entity_value, safe="")
    return f"{ONVISTA_API}/instruments/{entity_type}/{entity_value}/quote"


def history_url(instrument: Instrument, upstream_range: str) -> str:
    entity_type = urllib.parse.quote(instrument.entity_type, safe="")
    entity_value = urllib.parse.quote(instrument.entity_value, safe="")
    upstream = urllib.parse.quote(upstream_range, safe="")
    return (
        f"{ONVISTA_API}/instruments/{entity_type}/{entity_value}"
        f"/simple_chart_history?range={upstream}"
    )


def fetch_quote(instrument: Instrument) -> dict[str, Any]:
    return quote_from_payload(fetch_json(quote_url(instrument), "quotes"), instrument)


def fetch_history(instrument: Instrument, upstream_range: str) -> dict[str, Any]:
    points, meta = parse_series(
        fetch_json(history_url(instrument, upstream_range), "series")
    )
    if not points:
        raise UpstreamError("history payload has no usable points")
    return {
        "id": instrument.id,
        "points": points,
        "currency": meta.get("currency") or instrument.currency,
        "unit": meta.get("unit") or instrument.unit_label,
        "fetched_at": now_ms(),
        "stale": False,
    }


def anchor_url(instrument: Instrument) -> str:
    """``performance_values``: the part of the history family that still answers.

    ``simple_chart_history`` returns its 429 to every anonymous caller (2026-12-04
    on), this one returns 200 -- so it is the only way to backfill the window the
    recorded samples cannot cover yet.
    """

    entity_type = urllib.parse.quote(instrument.entity_type, safe="")
    entity_value = urllib.parse.quote(instrument.entity_value, safe="")
    return (
        f"{ONVISTA_API}/instruments/{entity_type}/{entity_value}"
        f"/performance_values?range={ANCHOR_UPSTREAM_RANGE}"
    )


def fetch_anchors(instrument: Instrument) -> dict[str, Any]:
    points = parse_anchors(fetch_json(anchor_url(instrument), "anchors"))
    if not points:
        raise UpstreamError("performance_values payload has no usable anchors")
    return {"id": instrument.id, "points": points, "fetched_at": now_ms()}


def daily_url(symbol: str) -> str:
    """Yahoo's chart endpoint for one ticker, five years of daily closes.

    ``^GSPC`` and ``BZ=F`` are quoted because the ticker carries ``^`` and ``=``
    and the path segment must stay percent-encoded (``%5EGSPC``, ``BZ%3DF``).
    """

    quoted = urllib.parse.quote(symbol, safe="")
    return (
        f"{YAHOO_API}/{quoted}?range={DAILY_UPSTREAM_RANGE}"
        f"&interval={DAILY_UPSTREAM_INTERVAL}"
    )


def parse_yahoo_series(payload: Any) -> tuple[list[list[float]], str]:
    """``(points, currency)`` from a Yahoo ``v8/finance/chart`` response.

    The shape is two parallel arrays (``timestamp`` in epoch seconds and
    ``indicators.quote[0].close``), and a series that simply has no print for a
    day -- a holiday, a halted instrument -- carries ``null`` in the close array
    rather than skipping the timestamp.  Those gaps are dropped instead of being
    carried as zeros, which would draw a crash to the floor.
    """

    if not isinstance(payload, dict):
        raise UpstreamError("daily series payload is not an object")
    chart = payload.get("chart")
    if not isinstance(chart, dict):
        raise UpstreamError("daily series payload has no chart block")
    error = chart.get("error")
    if error:
        message = error.get("description") if isinstance(error, dict) else error
        raise UpstreamError(f"daily series error: {message}")
    results = chart.get("result")
    if not isinstance(results, list) or not results:
        raise UpstreamError("daily series payload has no result")
    result = results[0]
    if not isinstance(result, dict):
        raise UpstreamError("daily series result is not an object")
    stamps = result.get("timestamp")
    indicators = result.get("indicators")
    if (
        not isinstance(stamps, list)
        or not isinstance(indicators, dict)
        or not isinstance(indicators.get("quote"), list)
        or not indicators["quote"]
        or not isinstance(indicators["quote"][0], dict)
    ):
        raise UpstreamError("daily series payload has no quote series")
    closes = indicators["quote"][0].get("close")
    if not isinstance(closes, list):
        raise UpstreamError("daily series payload has no closes")
    points: list[list[float]] = []
    for stamp, close in zip(stamps, closes):
        seconds = _as_float(stamp)
        value = _as_float(close)
        if seconds is None or value is None or value <= 0.0:
            continue
        points.append([int(seconds * 1000), value])
    meta = result.get("meta")
    currency = ""
    if isinstance(meta, dict) and isinstance(meta.get("currency"), str):
        currency = meta["currency"].strip().upper()
    return normalise_points(points), currency


def compose_daily(
    points: Iterable[Iterable[float]],
    *,
    invert: bool = False,
    reference: Iterable[Iterable[float]] | None = None,
    tolerance_ms: int = DAILY_REFERENCE_TOLERANCE,
) -> list[list[float]]:
    """Turn one upstream series into the unit the card prints.

    ``invert`` takes the reciprocal (EUR/USD -> USD/EUR) and ``reference``
    divides by another series (gold in USD / USD-per-EUR = gold in EUR), pairing
    each point with the temporally closest reference point within
    ``tolerance_ms``.  A point without a usable rate is dropped rather than
    divided by the nearest rate a month away.
    """

    source = normalise_points([list(point) for point in points])
    if not source:
        return []
    if invert:
        source = [[stamp, 1.0 / value] for stamp, value in source if value > 0.0]
    if reference is None:
        return source
    rates = normalise_points([list(point) for point in reference])
    if not rates:
        return []
    rate_stamps = [int(point[0]) for point in rates]
    composed: list[list[float]] = []
    for stamp, value in source:
        index = bisect.bisect_left(rate_stamps, int(stamp))
        candidates = [i for i in (index - 1, index) if 0 <= i < len(rate_stamps)]
        if not candidates:
            continue
        best = min(candidates, key=lambda i: abs(rate_stamps[i] - int(stamp)))
        if abs(rate_stamps[best] - int(stamp)) > tolerance_ms:
            continue
        rate = rates[best][1]
        if rate <= 0.0:
            continue
        composed.append([int(stamp), value / rate])
    return composed


def fetch_daily_symbol(symbol: str) -> dict[str, Any]:
    """One daily series from the daily backfill's upstream (see DAILY_*)."""

    points, currency = parse_yahoo_series(
        fetch_json(daily_url(symbol), "daily", headers=YAHOO_HEADERS)
    )
    if len(points) < 2:
        raise UpstreamError(f"{symbol} has no usable daily closes")
    return {
        "symbol": symbol,
        "points": points,
        "currency": currency,
        "fetched_at": now_ms(),
    }


class DiskCache:
    """Small JSON cache with atomic writes.

    A missing or read-only cache directory is not fatal: the service keeps
    serving from memory and simply loses warm data on restart.
    """

    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.writable = False
        self._lock = threading.Lock()
        try:
            directory.mkdir(parents=True, exist_ok=True)
            probe = directory / ".write-probe"
            probe.write_text("ok", encoding="utf-8")
            probe.unlink()
            self.writable = True
            LOG.info("cache directory %s is writable", directory)
        except OSError as exc:
            LOG.warning(
                "cache directory %s is not writable (%s); continuing memory-only",
                directory,
                exc,
            )

    def load(self, key: str) -> dict[str, Any]:
        path = self.directory / f"{key}.json"
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return {}
        except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
            LOG.warning("ignoring cache %s: %s", path, exc)
            return {}
        if not isinstance(document, dict):
            LOG.warning("ignoring cache %s: top level is not an object", path)
            return {}
        return {
            item_id: record
            for item_id, record in document.items()
            if isinstance(item_id, str) and isinstance(record, dict)
        }

    def save(self, key: str, records: Mapping[str, Any]) -> None:
        if not self.writable or not records:
            return
        payload = json.dumps(records, separators=(",", ":"), allow_nan=False)
        with self._lock:
            try:
                handle_fd, temp_name = tempfile.mkstemp(
                    prefix=f".{key}.", suffix=".tmp", dir=self.directory
                )
                try:
                    with os.fdopen(handle_fd, "w", encoding="utf-8") as handle:
                        handle.write(payload)
                        handle.flush()
                        os.fsync(handle.fileno())
                    os.replace(temp_name, self.directory / f"{key}.json")
                except BaseException:
                    try:
                        os.unlink(temp_name)
                    except OSError:
                        pass
                    raise
            except OSError as exc:
                LOG.warning("could not write cache %s: %s", key, exc)

class HistoryStore:
    """Append-only price samples that this service records from its own quotes.

    Onvista closed ``simple_chart_history`` to anonymous callers on 2026-12-04 --
    every range, three independent networks, with and without ``Referer``/
    ``X-ov-token``/cookies -- while ``quote`` kept answering.  That leaves exactly
    one source for a chart line: the history recorded here.  Each successful
    quote poll appends one ``[epoch_ms, last]`` sample per instrument, and the
    dashboard draws its line from those samples whenever the upstream series is
    missing or stale.

    One JSON object per line, one file per instrument (``<id>.jsonl``)::

        {"t":1794500479000,"v":25.5}

    A missing or read-only directory is not fatal: recording turns itself off and
    the dashboard falls back to whatever the upstream still answers.
    """

    def __init__(self, directory: Path, enabled: bool | None = None) -> None:
        self.directory = Path(directory) / "history"
        self.enabled = HISTORY_ENABLED if enabled is None else bool(enabled)
        self.writable = False
        self._lock = threading.Lock()
        # Newest sample timestamp per instrument, so a closed market (the quote
        # timestamp stops moving) cannot append the same instant twice.
        self._last_stamp: dict[str, int] = {}
        # Parsed file per instrument, keyed by (mtime_ns, size): a dashboard
        # build must not re-parse ten files nobody has appended to.
        self._loaded: dict[str, tuple[int, int, list[list[float]]]] = {}
        # Same for the anchors and the daily series, which are a document per
        # instrument rather than an append-only log.  Keyed by (kind, item_id).
        self._documents: dict[
            tuple[str, str], tuple[int, int, list[list[float]], dict[str, Any]]
        ] = {}
        self._stats: dict[str, Any] = {}
        # ``-inf``, never ``0.0``: the stamp is compared against
        # ``time.monotonic()``, which is the *host's* uptime (a container shares
        # the kernel clock), so on a machine up for less than the window a
        # zeroed stamp reads as "a moment ago" -- the cache would never be
        # filled and an invalidation would be ignored.
        self._stats_at = float("-inf")
        self._compacted_at = 0.0
        if not self.enabled:
            LOG.info("chart history recording disabled (MARKETS_HISTORY_ENABLED=0)")
            return
        try:
            self.directory.mkdir(parents=True, exist_ok=True)
            probe = self.directory / ".write-probe"
            probe.write_text("ok", encoding="utf-8")
            probe.unlink()
            self.writable = True
            LOG.info("recording chart history in %s", self.directory)
        except OSError as exc:
            LOG.warning(
                "history directory %s is not writable (%s); charts keep using the "
                "upstream series only",
                self.directory,
                exc,
            )

    # -- files ------------------------------------------------------------

    def path(self, item_id: str) -> Path | None:
        if not ID_RE.match(item_id):
            return None
        return self.directory / f"{item_id}.jsonl"

    @staticmethod
    def _parse_line(line: str) -> list[float] | None:
        try:
            record = json.loads(line)
        except (json.JSONDecodeError, UnicodeDecodeError, ValueError):
            return None
        if not isinstance(record, dict):
            return None
        stamp = parse_time(record.get("t"))
        value = _as_float(record.get("v"))
        if stamp is None or value is None:
            return None
        return [stamp, value]

    def _read(self, path: Path) -> list[list[float]]:
        deduped: dict[int, float] = {}
        try:
            with path.open("r", encoding="utf-8", errors="replace") as handle:
                for line in handle:
                    point = self._parse_line(line)
                    if point is not None:
                        deduped[int(point[0])] = point[1]
        except OSError as exc:
            LOG.warning("could not read %s: %s", path, exc)
            return []
        return [[stamp, deduped[stamp]] for stamp in sorted(deduped)]

    def _last_line_stamp(self, path: Path) -> int | None:
        """Newest timestamp on disk, read from the tail of the file only."""

        try:
            with path.open("rb") as handle:
                handle.seek(0, os.SEEK_END)
                size = handle.tell()
                handle.seek(max(0, size - 256))
                tail = handle.read().decode("utf-8", "replace")
        except OSError:
            return None
        for line in reversed(tail.splitlines()):
            point = self._parse_line(line)
            if point is not None:
                return int(point[0])
        return None

    # -- recording --------------------------------------------------------

    def append(self, samples: Mapping[str, tuple[int, float]]) -> int:
        """Append one sample per instrument; returns the number of lines written."""

        if not self.writable or not samples:
            return 0
        written = 0
        with self._lock:
            for item_id, sample in samples.items():
                path = self.path(item_id)
                if path is None:
                    continue
                stamp = parse_time(sample[0])
                value = _as_float(sample[1])
                if stamp is None or value is None:
                    continue
                if item_id not in self._last_stamp:
                    self._last_stamp[item_id] = self._last_line_stamp(path) or 0
                if stamp <= self._last_stamp[item_id]:
                    # The market is closed and the quote timestamp has not moved:
                    # a second sample at the same instant would only add a
                    # duplicate point to the line.
                    continue
                line = json.dumps({"t": stamp, "v": value}, separators=(",", ":"))
                try:
                    with path.open("a", encoding="utf-8") as handle:
                        handle.write(line + "\n")
                except OSError as exc:
                    LOG.warning("could not append to %s: %s", path, exc)
                    break
                self._last_stamp[item_id] = stamp
                self._loaded.pop(item_id, None)
                self._stats_at = float("-inf")
                written += 1
        return written

    def load(self, item_id: str, since_ms: int | None = None) -> list[list[float]]:
        """Recorded samples for one instrument, oldest first."""

        if not self.enabled:
            return []
        path = self.path(item_id)
        if path is None:
            return []
        try:
            info = path.stat()
        except OSError:
            return []
        key = (info.st_mtime_ns, info.st_size)
        with self._lock:
            cached = self._loaded.get(item_id)
        if cached is None or cached[0] != key[0] or cached[1] != key[1]:
            points = self._read(path)
            with self._lock:
                cached = self._loaded[item_id] = (key[0], key[1], points)
        points = cached[2]
        if since_ms is None:
            return [list(point) for point in points]
        return [list(point) for point in points if point[0] >= since_ms]

    # -- anchors ----------------------------------------------------------

    def document_path(self, item_id: str, kind: str) -> Path | None:
        """Where one instrument's ``kind`` document lives (``<id>.<kind>.json``).

        A document is a snapshot that is rewritten whenever it is refetched, not
        an append-only log -- putting one in the ``.jsonl`` would mean inserting
        out-of-order lines into a file whose whole design assumes monotonic
        appends.  Two kinds exist: the dated ``anchors`` and the ``daily``
        backfilled series (see DAILY_*).
        """

        if kind not in DOCUMENT_KINDS or not ID_RE.match(item_id):
            return None
        return self.directory / f"{item_id}.{kind}.json"

    def anchor_path(self, item_id: str) -> Path | None:
        """Where one instrument's backfilled anchors live (``<id>.anchors.json``)."""

        return self.document_path(item_id, "anchors")

    def daily_path(self, item_id: str) -> Path | None:
        """Where one instrument's backfilled daily series lives."""

        return self.document_path(item_id, "daily")

    def save_document(
        self,
        item_id: str,
        kind: str,
        points: Iterable[Iterable[float]],
        fetched_at: int,
        extra: Mapping[str, Any] | None = None,
    ) -> bool:
        """Atomically (re)write one instrument's document; False when it cannot.

        ``extra`` is merged into the document next to ``fetched_at``/``points``;
        the daily series stamps its ``source`` there so a config change cannot
        blend two different quantities into one line.
        """

        path = self.document_path(item_id, kind)
        if not self.writable or path is None:
            return False
        cleaned: dict[int, float] = {}
        for point in points:
            stamp = parse_time(point[0])
            value = _as_float(point[1])
            if stamp is None or value is None or value <= 0.0:
                continue
            cleaned[stamp] = value
        if not cleaned:
            return False
        document = json.dumps(
            {
                **(dict(extra) if extra else {}),
                "fetched_at": int(fetched_at),
                "points": [[stamp, cleaned[stamp]] for stamp in sorted(cleaned)],
            },
            separators=(",", ":"),
        )
        temp_name = ""
        with self._lock:
            try:
                handle_fd, temp_name = tempfile.mkstemp(
                    prefix=f".{path.stem}.", suffix=".tmp", dir=self.directory
                )
                with os.fdopen(handle_fd, "w", encoding="utf-8") as handle:
                    handle.write(document)
                    handle.flush()
                    os.fsync(handle.fileno())
                os.replace(temp_name, path)
            except OSError as exc:
                LOG.warning("could not save %s to %s: %s", kind, path, exc)
                if temp_name:
                    try:
                        os.unlink(temp_name)
                    except OSError:
                        pass
                return False
            self._documents.pop((kind, item_id), None)
            self._stats_at = float("-inf")
        return True

    def save_anchors(
        self, item_id: str, points: Iterable[Iterable[float]], fetched_at: int
    ) -> bool:
        """Atomically (re)write one instrument's anchors; False when it cannot."""

        return self.save_document(item_id, "anchors", points, fetched_at)

    def save_daily(
        self,
        item_id: str,
        points: Iterable[Iterable[float]],
        fetched_at: int,
        source: str,
    ) -> bool:
        """Atomically (re)write one instrument's daily series."""

        return self.save_document(
            item_id, "daily", points, fetched_at, extra={"source": source}
        )

    def _read_document(
        self, path: Path
    ) -> tuple[int, list[list[float]], dict[str, Any]]:
        """``(fetched_at_ms, points, meta)``; ``(0, [], {})`` if unusable."""

        try:
            document = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return 0, [], {}
        except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
            LOG.warning("ignoring %s: %s", path, exc)
            return 0, [], {}
        if not isinstance(document, dict):
            LOG.warning("ignoring %s: top level is not an object", path)
            return 0, [], {}
        meta = {key: value for key, value in document.items() if key != "points"}
        return (
            parse_time(document.get("fetched_at")) or 0,
            normalise_points(document.get("points")),
            meta,
        )

    def _read_anchors(self, path: Path) -> tuple[int, list[list[float]]]:
        """``(fetched_at_ms, points)`` of one anchor file; ``(0, [])`` if unusable."""

        fetched_at, points, _meta = self._read_document(path)
        return fetched_at, points

    def load_document(
        self,
        item_id: str,
        kind: str,
        since_ms: int | None = None,
        match: Mapping[str, Any] | None = None,
    ) -> list[list[float]]:
        """Stored points of one document, oldest first, filtered by window.

        A missing file is the normal state before the first refetch, so this
        returns an empty list instead of raising.  ``match`` requires those
        document fields to have exactly those values (the daily series uses it
        to refuse a series that was fetched for another symbol).
        """

        if not self.enabled:
            return []
        path = self.document_path(item_id, kind)
        if path is None:
            return []
        try:
            info = path.stat()
        except OSError:
            return []
        key = (info.st_mtime_ns, info.st_size)
        with self._lock:
            cached = self._documents.get((kind, item_id))
        if cached is None or cached[0] != key[0] or cached[1] != key[1]:
            _fetched_at, points, meta = self._read_document(path)
            with self._lock:
                cached = self._documents[(kind, item_id)] = (
                    key[0],
                    key[1],
                    points,
                    meta,
                )
        points, meta = cached[2], cached[3]
        if match and any(meta.get(name) != value for name, value in match.items()):
            return []
        if since_ms is None:
            return [list(point) for point in points]
        return [list(point) for point in points if point[0] >= since_ms]

    def load_anchors(
        self, item_id: str, since_ms: int | None = None
    ) -> list[list[float]]:
        """Backfilled anchors for one instrument, oldest first.

        A missing file is the normal state before the first refetch, so this
        returns an empty list instead of raising -- the chart falls back to the
        samples the service records itself.
        """

        return self.load_document(item_id, "anchors", since_ms)

    def load_daily(
        self, item_id: str, source: str, since_ms: int | None = None
    ) -> list[list[float]]:
        """Backfilled daily series for one instrument, oldest first.

        ``source`` is the stamp the stored document was written for (see
        DailySeries.key): a document fetched for another symbol is ignored, so
        editing instruments.json cannot stitch two quantities into one line.
        """

        return self.load_document(
            item_id, "daily", since_ms, match={"source": source}
        )

    # -- housekeeping -----------------------------------------------------

    @staticmethod
    def _bucket(stamp_ms: int, now: float) -> int:
        age = now - stamp_ms / 1000.0
        if age <= HISTORY_FULL_RESOLUTION:
            return stamp_ms
        if age <= HISTORY_HOURLY_UNTIL:
            return stamp_ms // 3600000
        return stamp_ms // 86400000

    @classmethod
    def _downsample(cls, points: list[list[float]], now: float) -> list[list[float]]:
        """Keep the newest sample of every bucket in the older part of a line."""

        kept: list[list[float]] = []
        previous: int | None = None
        for point in reversed(points):
            bucket = cls._bucket(int(point[0]), now)
            if previous is None or bucket != previous:
                kept.append(point)
                previous = bucket
        kept.reverse()
        return kept

    def compact(self, now: float | None = None) -> bool:
        """Downsample the old part of every file; True when one was rewritten."""

        if not self.writable:
            return False
        current = time.time() if now is None else now
        rewritten = False
        with self._lock:
            for path in sorted(self.directory.glob("*.jsonl")):
                points = self._read(path)
                if len(points) < 3:
                    continue
                kept = self._downsample(points, current)
                if len(kept) == len(points):
                    continue
                temp_name = ""
                try:
                    handle_fd, temp_name = tempfile.mkstemp(
                        prefix=f".{path.stem}.", suffix=".tmp", dir=self.directory
                    )
                    with os.fdopen(handle_fd, "w", encoding="utf-8") as handle:
                        for stamp, value in kept:
                            line = json.dumps(
                                {"t": int(stamp), "v": value}, separators=(",", ":")
                            )
                            handle.write(line + "\n")
                        handle.flush()
                        os.fsync(handle.fileno())
                    os.replace(temp_name, path)
                except OSError as exc:
                    LOG.warning("could not compact %s: %s", path, exc)
                    if temp_name:
                        try:
                            os.unlink(temp_name)
                        except OSError:
                            pass
                    continue
                self._loaded.pop(path.stem, None)
                self._last_stamp.pop(path.stem, None)
                rewritten = True
            self._compacted_at = current
            self._stats_at = float("-inf")
        if rewritten:
            LOG.info("compacted the recorded history in %s", self.directory)
        return rewritten

    def maybe_compact(self, now: float | None = None) -> None:
        current = time.time() if now is None else now
        if current - self._compacted_at < HISTORY_COMPACT_INTERVAL:
            return
        try:
            self.compact(current)
        except OSError as exc:  # housekeeping must never break a poll
            LOG.warning("could not compact the recorded history: %s", exc)

    # -- reporting --------------------------------------------------------

    def _count(self) -> dict[str, Any]:
        instruments = 0
        samples = 0
        first: int | None = None
        for path in sorted(self.directory.glob("*.jsonl")):
            points = self._read(path)
            if not points:
                continue
            instruments += 1
            samples += len(points)
            if first is None or points[0][0] < first:
                first = int(points[0][0])
        # The backfill: how many instruments have a usable anchor set, and when
        # the oldest of them was fetched (the honest "as of" for the whole set).
        anchor_instruments = 0
        anchors_fetched_at: int | None = None
        for path in sorted(self.directory.glob("*.anchors.json")):
            fetched_at, points = self._read_anchors(path)
            if len(points) < 2:
                continue
            anchor_instruments += 1
            if fetched_at and (
                anchors_fetched_at is None or fetched_at < anchors_fetched_at
            ):
                anchors_fetched_at = fetched_at
        # The daily series backfill (DAILY_*): the only *dense* history the six
        # markets instruments have, so this reports the same three things.
        daily_instruments = 0
        daily_points = 0
        daily_fetched_at: int | None = None
        for path in sorted(self.directory.glob("*.daily.json")):
            fetched_at, points, _meta = self._read_document(path)
            if len(points) < 2:
                continue
            daily_instruments += 1
            daily_points += len(points)
            if fetched_at and (
                daily_fetched_at is None or fetched_at < daily_fetched_at
            ):
                daily_fetched_at = fetched_at
        return {
            "enabled": True,
            "writable": self.writable,
            "directory": str(self.directory),
            "instruments": instruments,
            "samples": samples,
            "stored_since": iso_utc(first),
            "compacted_at": (
                iso_utc(int(self._compacted_at * 1000)) if self._compacted_at else None
            ),
            "anchor_instruments": anchor_instruments,
            "anchors_fetched_at": iso_utc(anchors_fetched_at),
            "daily_instruments": daily_instruments,
            "daily_points": daily_points,
            "daily_fetched_at": iso_utc(daily_fetched_at),
        }

    def stats(self) -> dict[str, Any]:
        """What /api/dashboard and /api/healthz report about the recording."""

        if not self.enabled:
            return {
                "enabled": False,
                "writable": False,
                "directory": str(self.directory),
                "instruments": 0,
                "samples": 0,
                "stored_since": None,
                "compacted_at": None,
                "anchor_instruments": 0,
                "anchors_fetched_at": None,
                "daily_instruments": 0,
                "daily_points": 0,
                "daily_fetched_at": None,
            }
        now = time.monotonic()
        with self._lock:
            if not self._stats or now - self._stats_at > 60.0:
                self._stats = self._count()
                self._stats_at = now
            return dict(self._stats)

@dataclass
class Snapshot:
    value: dict[str, Any] = field(default_factory=dict)
    # ``status`` is carried alongside the message so the caller can tell a quota
    # (HTTP 429) from a real outage; see _retry_delay().
    errors: list[dict[str, Any]] = field(default_factory=list)
    expires_at: float = 0.0
    fetched_at: float = 0.0
    stale: bool = False


def _retry_delay(
    errors: Iterable[Mapping[str, Any]], *, partial: bool, scope: str
) -> float:
    """How long a snapshot that produced ``errors`` stays cached.

    A rate-limited failure must not be retried on the short failure timer: the
    gate already knows how long the upstream wants to be left alone, and
    undercutting it is exactly what turns one 429 into a sustained block.  A 403
    counts the same way, and it pauses the whole host, so ask for the cooldown
    that actually applies rather than just this scope's.
    """

    delay = float(CACHE_RETRY_AFTER_PARTIAL if partial else CACHE_RETRY_AFTER_FAILURE)
    if any(
        error.get("status") in (HTTPStatus.TOO_MANY_REQUESTS, HTTPStatus.FORBIDDEN)
        for error in errors
    ):
        delay = max(delay, _UPSTREAM_GATES.pause_remaining(scope))
    return delay


RANGE_POINT_LIMITS = {
    "1w": 600,
    "1m": 500,
    "3m": 500,
    "6m": 500,
    "1y": 600,
    "5y": 800,
    "max": 1000,
}


def downsample(points: list[list[float]], limit: int) -> list[list[float]]:
    """Keep at most ``limit`` evenly-spaced points, always including the ends."""

    if limit <= 2 or len(points) <= limit:
        return points
    step = (len(points) - 1) / float(limit - 1)
    picked: list[list[float]] = []
    previous_index = -1
    for position in range(limit - 1):
        index = int(round(position * step))
        if index <= previous_index:
            continue
        picked.append(points[index])
        previous_index = index
    if picked and picked[-1] is not points[-1]:
        picked.append(points[-1])
    return picked


class MarketData:
    """Caches quotes and one chart series per range, with stale-while-error."""

    def __init__(
        self,
        config: DashboardConfig,
        cache: DiskCache,
        history: "HistoryStore | None" = None,
        ledger: "LedgerSeries | None" = None,
    ) -> None:
        self.config = config
        self.cache = cache
        # Default state directory: MARKETS_STATE_DIR when set (the container's
        # /state bind mount), else the cache directory, so a bare run and the
        # tests stay inside their own temporary directory.
        self.history = history if history is not None else HistoryStore(
            Path(STATE_DIR_ENV) if STATE_DIR_ENV else cache.directory
        )
        # The fund NAV history price-fetcher already maintains (prices.bean), read
        # read-only.  A path that does not exist is fine: those cards then fall
        # back to the anchors and the samples recorded here.
        self.ledger = ledger if ledger is not None else LedgerSeries(LEDGER_FILE)
        # Stops the quote-poll timer on shutdown (see sample_loop).
        self._sampler_stop = threading.Event()
        # Sentinel, not 0.0: see HistoryStore.__init__ -- with monotonic
        # (host uptime) a zeroed stamp means "just now" on a fresh boot and
        # the first sample of the process would be throttled away.
        self._last_sample = float("-inf")
        # When the dated anchors were last refetched (monotonic).  Anchors are a
        # daily thing, so this keeps the backfill off the request path.
        self._anchors_at = float("-inf")
        self._anchor_lock = threading.Lock()
        # The daily series backfill (DAILY_*): same shape, own gate scope and its
        # own lock so a slow Yahoo fan-out cannot block the anchor fan-out.
        self._daily_at = float("-inf")
        self._daily_lock = threading.Lock()
        self._daily_error: str | None = None
        self.executor = ThreadPoolExecutor(
            max_workers=UPSTREAM_WORKERS, thread_name_prefix="onvista"
        )
        self.join_pool = ThreadPoolExecutor(
            max_workers=4, thread_name_prefix="markets-join"
        )
        self._quote_lock = threading.Lock()
        self._quotes = Snapshot()
        self._series_locks = {key: threading.Lock() for key in RANGES}
        self._series = {key: Snapshot() for key in RANGES}
        self._state_lock = threading.Lock()
        self._recent_errors: deque[dict[str, Any]] = deque(maxlen=16)
        self._started_at = time.time()
        self._closed = False

    # -- task fan-out -----------------------------------------------------

    @staticmethod
    def _guard(task: Callable[[], Any]) -> Any:
        try:
            return task()
        except UpstreamError:
            raise
        except Exception as exc:  # a bug in one instrument must not sink the rest
            raise UpstreamError(f"{type(exc).__name__}: {exc}") from exc

    def _run_tasks(
        self, tasks: Mapping[str, Callable[[], Any]], label: str
    ) -> tuple[dict[str, Any], list[dict[str, Any]]]:
        if not tasks:
            return {}, []
        futures: dict[Any, str] = {}
        errors: list[dict[str, Any]] = []
        for item_id, task in tasks.items():
            try:
                futures[self.executor.submit(self._guard, task)] = item_id
            except RuntimeError as exc:
                errors.append({"id": item_id, "message": f"worker pool closed: {exc}"})
        done, not_done = wait(futures, timeout=max(0.1, REQUEST_DEADLINE))
        results: dict[str, Any] = {}
        for future in done:
            item_id = futures[future]
            try:
                results[item_id] = future.result()
            except Exception as exc:
                message = str(exc).strip() or type(exc).__name__
                errors.append(
                    {
                        "id": item_id,
                        "message": message[:300],
                        "status": getattr(exc, "status", None),
                    }
                )
        for future in not_done:
            item_id = futures[future]
            future.cancel()
            errors.append(
                {
                    "id": item_id,
                    "message": f"timed out after {REQUEST_DEADLINE:.0f}s",
                    "status": None,
                }
            )
        errors.sort(key=lambda item: item["id"])
        LOG.info("%s: %d ok, %d failed", label, len(results), len(errors))
        return results, errors

    @staticmethod
    def _stale_copy(records: Mapping[str, Any]) -> dict[str, Any]:
        return {
            item_id: dict(record, stale=True)
            for item_id, record in records.items()
            if isinstance(record, dict)
        }

    def _record_errors(self, scope: str, errors: Iterable[dict[str, Any]]) -> None:
        stamp = iso_utc(now_ms())
        with self._state_lock:
            for error in errors:
                self._recent_errors.append(
                    {
                        "scope": scope,
                        "id": error.get("id", ""),
                        "message": error.get("message", ""),
                        "at": stamp,
                        "_epoch": time.time(),
                    }
                )

    # -- quotes -----------------------------------------------------------

    def _record_samples(self, quotes: Mapping[str, Any]) -> None:
        """Keep the chart history this service can call its own.

        Called from the quote poll: those are the only values that still flow
        while Onvista keeps its history endpoint shut.  The sample timestamp is
        the quote's own (``datetimeLast``), not the fetch time, so a line built
        from it matches the "as of" the card shows.
        """

        if not quotes:
            return
        now = time.monotonic()
        if now - self._last_sample < HISTORY_MIN_INTERVAL:
            return
        samples: dict[str, tuple[int, float]] = {}
        fallback = now_ms()
        for item_id, record in quotes.items():
            value = _as_float(record.get("last"))
            if value is None:
                continue
            stamp = parse_time(record.get("ts")) or fallback
            samples[item_id] = (stamp, value)
        if self.history.append(samples):
            self._last_sample = now
            self.history.maybe_compact()

    def get_quotes(
        self, force: bool = False
    ) -> tuple[dict[str, Any], list[dict[str, Any]], bool]:
        now = time.monotonic()
        with self._quote_lock:
            snapshot = self._quotes
            if force and time.time() - snapshot.fetched_at > 15:
                snapshot.expires_at = 0.0
            if snapshot.expires_at > now:
                return snapshot.value, list(snapshot.errors), snapshot.stale

            base = (
                self._stale_copy(snapshot.value)
                if snapshot.value
                else self._stale_copy(self.cache.load("quotes"))
            )
            tasks = {
                instrument.id: (lambda inst=instrument: fetch_quote(inst))
                for instrument in self.config.instruments.values()
            }
            results, errors = self._run_tasks(tasks, "quotes")
            merged = dict(base)
            merged.update(results)
            for item_id in self.config.instruments:
                merged.setdefault(
                    item_id, {"id": item_id, "last": None, "stale": True}
                )

            all_ok = len(results) == len(self.config.instruments)
            snapshot.value = merged
            snapshot.errors = errors
            snapshot.stale = not all_ok
            snapshot.fetched_at = time.time()
            if all_ok:
                # The upstream's own Cache-Control: max-age is a floor: if it says
                # the body stays valid for 30 min, re-fetching sooner is quota
                # spent on identical bytes.
                snapshot.expires_at = now + max(
                    float(QUOTE_TTL), _UPSTREAM_CACHE.floor("quotes")
                )
            else:
                snapshot.expires_at = now + _retry_delay(
                    errors, partial=bool(results), scope="quotes"
                )
            self.cache.save(
                "quotes",
                {
                    item_id: record
                    for item_id, record in merged.items()
                    if record.get("last") is not None
                },
            )
            self._record_errors("quote", errors)
            self._record_samples(results)
            return snapshot.value, list(errors), snapshot.stale

    @staticmethod
    def _normalise_points(points: Any) -> list[list[float]]:
        return normalise_points(points)

    # -- chart series -----------------------------------------------------

    @staticmethod
    def _range_start_ms(range_key: str) -> int | None:
        """First moment a range covers, or None for MAX ("everything stored")."""

        seconds = RANGES[range_key].get("seconds")
        return now_ms() - int(float(seconds) * 1000) if seconds else None

    def _local_points(self, item_id: str, range_key: str) -> list[list[float]]:
        return self.history.load(item_id, self._range_start_ms(range_key))

    def _anchor_points(self, item_id: str, range_key: str) -> list[list[float]]:
        """The backfilled anchors that fall inside the selected window."""

        return self.history.load_anchors(item_id, self._range_start_ms(range_key))

    def _ledger_points(self, item_id: str, range_key: str) -> list[list[float]]:
        """The daily NAV series price-fetcher wrote for this instrument, if any."""

        symbol = self.config.instruments[item_id].ledger_symbol
        if not symbol:
            return []
        return self.ledger.points(symbol, self._range_start_ms(range_key))

    def _daily_points(self, item_id: str, range_key: str) -> list[list[float]]:
        """The backfilled daily series for this instrument, if it has one."""

        plan = self.config.instruments[item_id].daily
        if plan is None:
            return []
        return self.history.load_daily(
            item_id, plan.key(), self._range_start_ms(range_key)
        )

    def _refresh_daily(self) -> None:
        """Backfill the daily series for the instruments the ledger does not cover.

        This is what turns the markets tab into charts with history: Onvista's
        ``*_history`` family is closed to anonymous callers, its anchors carry
        about 14 dates a year and the samples recorded here start at the deploy
        date, so a 1Y card was a straight stub (reported 2026-12-08).  One
        request per distinct symbol per DAILY_TTL, five years of daily closes
        each, then the same fan-out never runs again until the TTL expires.

        Everything here is best-effort: a failure keeps the last stored series
        (so a throttled or unreachable day still draws a line), and a read-only
        state directory only means the cards fall back to the anchors and the
        samples.  The error is kept for /api/healthz rather than raised.
        """

        if not DAILY_ENABLED or not self.history.writable:
            return
        instruments = [item for item in self.config.instruments.values() if item.daily]
        if not instruments:
            return
        now = time.monotonic()
        if now - self._daily_at < DAILY_TTL:
            return
        if not self._daily_lock.acquire(blocking=False):
            return  # another load is already refetching the series
        try:
            # Stamped even on failure: the gate knows how long to wait, and
            # re-probing a refused host on every dashboard load is the habit that
            # turns one 429 into a sustained block.
            self._daily_at = now
            symbols: list[str] = []
            for instrument in instruments:
                for symbol in instrument.daily.symbols():  # type: ignore[union-attr]
                    if symbol not in symbols:
                        symbols.append(symbol)
            tasks = {
                symbol: (lambda wanted=symbol: fetch_daily_symbol(wanted))
                for symbol in symbols
            }
            results, errors = self._run_tasks(tasks, "daily")
            series = {
                symbol: record.get("points") or [] for symbol, record in results.items()
            }
            for instrument in instruments:
                plan = instrument.daily
                if plan is None:  # pragma: no cover - filtered above
                    continue
                primary = series.get(plan.symbol)
                if not primary:
                    continue
                points = compose_daily(
                    primary,
                    invert=plan.invert,
                    reference=series.get(plan.divide_by) if plan.divide_by else None,
                )
                if len(points) < 2:
                    continue
                fetched_at = results.get(plan.symbol, {}).get("fetched_at") or now_ms()
                self.history.save_daily(
                    instrument.id, points, int(fetched_at), plan.key()
                )
            self._record_errors("daily", errors)
            self._daily_error = errors[0]["message"] if errors else None
        finally:
            self._daily_lock.release()

    def _refresh_anchors(self) -> None:
        """Backfill the dated anchors from ``performance_values``, once per ANCHOR_TTL.

        ``simple_chart_history`` answers 429 to anonymous callers but
        ``performance_values`` does not, and it carries the price at a handful of
        dated offsets.  Ten requests a day is therefore enough to give every range
        a real shape instead of only the visits since the deploy -- and it is
        deliberately *not* a sampler: it never touches the throttled endpoint and
        never spends quota to make an intraday line denser.

        Nothing here is fatal: a read-only state directory or an upstream failure
        only means the charts keep using the samples recorded during visits.
        """

        if not ANCHORS_ENABLED or not self.history.writable:
            return
        now = time.monotonic()
        if now - self._anchors_at < ANCHOR_TTL:
            return
        if not self._anchor_lock.acquire(blocking=False):
            return  # another request is already refetching them
        try:
            # Set even when the fan-out fails: the gate already knows how long to
            # wait, and re-probing a closed endpoint on every load is the habit
            # that turned one 429 into a sustained block.
            self._anchors_at = now
            tasks = {
                instrument.id: (lambda inst=instrument: fetch_anchors(inst))
                for instrument in self.config.instruments.values()
            }
            results, errors = self._run_tasks(tasks, "anchors")
            for item_id, record in results.items():
                self.history.save_anchors(
                    item_id, record["points"], record["fetched_at"]
                )
            self._record_errors("anchors", errors)
        finally:
            self._anchor_lock.release()

    def get_series(
        self, range_key: str, force: bool = False
    ) -> tuple[dict[str, Any], list[dict[str, Any]], bool]:
        if range_key not in RANGES:
            raise KeyError(range_key)
        now = time.monotonic()
        lock = self._series_locks[range_key]
        with lock:
            snapshot = self._series[range_key]
            if force and time.time() - snapshot.fetched_at > 15:
                snapshot.expires_at = 0.0
            if snapshot.expires_at > now:
                return snapshot.value, list(snapshot.errors), snapshot.stale

            cache_key = f"series-{range_key}"
            if snapshot.value:
                base = self._stale_copy(snapshot.value)
            else:
                base = {}
                for item_id, record in self.cache.load(cache_key).items():
                    points = self._normalise_points(record.get("points"))
                    if points:
                        base[item_id] = dict(record, points=points, stale=True)

            upstream = RANGES[range_key]["upstream"]
            tasks = {
                instrument.id: (
                    lambda inst=instrument, upstream=upstream: fetch_history(
                        inst, upstream
                    )
                )
                for instrument in self.config.instruments.values()
            }
            results, errors = self._run_tasks(tasks, f"series {range_key}")
            merged = dict(base)
            merged.update(results)
            for item_id in self.config.instruments:
                merged.setdefault(
                    item_id, {"id": item_id, "points": [], "stale": True}
                )

            all_ok = len(results) == len(self.config.instruments)
            snapshot.value = merged
            snapshot.errors = errors
            snapshot.stale = not all_ok
            snapshot.fetched_at = time.time()
            if all_ok:
                # Same rule as the quotes: the configured TTL is a floor, and the
                # upstream's Cache-Control may raise it (never lower it).
                snapshot.expires_at = now + max(
                    float(RANGES[range_key]["ttl"]), _UPSTREAM_CACHE.floor("series")
                )
            else:
                snapshot.expires_at = now + _retry_delay(
                    errors, partial=bool(results), scope="series"
                )
            self.cache.save(
                cache_key,
                {
                    item_id: record
                    for item_id, record in merged.items()
                    if record.get("points")
                },
            )
            self._record_errors("series", errors)
            return snapshot.value, list(errors), snapshot.stale

    # -- dashboard payload ------------------------------------------------

    def _collect(
        self, range_key: str, force: bool
    ) -> tuple[
        dict[str, Any],
        list[dict[str, Any]],
        list[dict[str, Any]],
        list[dict[str, Any]],
        float,
        float,
    ]:
        try:
            quote_future = self.join_pool.submit(self.get_quotes, force)
            series_future = self.join_pool.submit(self.get_series, range_key, force)
            quotes, quote_errors, quote_stale = quote_future.result()
            series, series_errors, series_stale = series_future.result()
        except RuntimeError:
            quotes, quote_errors, quote_stale = self.get_quotes(force)
            series, series_errors, series_stale = self.get_series(range_key, force)
        with self._quote_lock:
            quotes_at = self._quotes.fetched_at
        with self._series_locks[range_key]:
            series_at = self._series[range_key].fetched_at
        return (
            quotes,
            series,
            quote_errors,
            series_errors,
            quotes_at,
            series_at,
        )

    def dashboard(
        self, range_key: str, force: bool = False
    ) -> tuple[dict[str, Any], int]:
        if range_key not in RANGES:
            raise KeyError(range_key)
        # Before the cards are built, so the first load after a restart already
        # has the backfill (once a day; the TTL keeps it off every other load).
        self._refresh_anchors()
        # And the dense daily series (once per DAILY_TTL): this is what gives the
        # markets tab a line instead of the smooth stub between two anchors.
        self._refresh_daily()
        (
            quotes,
            series,
            quote_errors,
            series_errors,
            quotes_at,
            series_at,
        ) = self._collect(range_key, force)

        instruments: dict[str, Any] = {}
        local_used = False
        anchors_used = False
        ledger_used = False
        daily_used = False
        for item_id, instrument in self.config.instruments.items():
            quote = quotes.get(item_id) or {}
            history = series.get(item_id) or {}
            upstream_points = self._normalise_points(history.get("points"))
            samples = self._local_points(item_id, range_key)
            anchors = self._anchor_points(item_id, range_key)
            ledger_points = self._ledger_points(item_id, range_key)
            daily_points = self._daily_points(item_id, range_key)
            if len(daily_points) >= 2 and anchors:
                # The dense series already fills this window, so keep only the
                # anchors that reach *further back*: an anchor dropped between
                # daily closes (the 1W high/low ones are exactly that) would draw
                # a zigzag the instrument never traded.
                anchors = [
                    point for point in anchors if point[0] < daily_points[0][0]
                ]
            # Upstream series first, then whatever dated points reach further back
            # (performance_values anchors), then the dense daily series, then the
            # fund NAV history price-fetcher writes into prices.bean (denser, so it
            # wins a shared date), then the samples recorded here -- the value this
            # service actually observed, so they win on any instant.  Onvista shut
            # its chart endpoint to anonymous callers, so everything after the
            # first step is what keeps a chart moving.
            points = merge_samples(upstream_points, anchors)
            points = merge_samples(points, daily_points)
            points = merge_samples(points, ledger_points)
            points = merge_samples(points, samples)
            points = merge_quote(points, quote)
            points_source = chart_source(
                upstream=len(upstream_points),
                samples=len(samples),
                anchors=len(anchors),
                ledger=len(ledger_points),
                daily=len(daily_points),
                stale=bool(history.get("stale")),
            )
            if "local" in points_source.split("+"):
                local_used = True
            if "anchors" in points_source.split("+"):
                anchors_used = True
            if "ledger" in points_source.split("+"):
                ledger_used = True
            if "daily" in points_source.split("+"):
                daily_used = True
            window = window_stats(points)
            chart_points = downsample(
                points, RANGE_POINT_LIMITS.get(range_key, 600)
            )

            quote_last = _as_float(quote.get("last"))
            if quote_last is not None:
                quote_block: dict[str, Any] | None = {
                    "last": quote_last,
                    "previous": _as_float(quote.get("previous")),
                    "change": _as_float(quote.get("change")),
                    "change_pct": _as_float(quote.get("change_pct")),
                    "ts": parse_time(quote.get("ts")),
                    "fetched_at": parse_time(quote.get("fetched_at")),
                    "stale": bool(quote.get("stale")),
                    "derived": False,
                }
            elif points:
                quote_block = {
                    "last": points[-1][1],
                    "previous": None,
                    "change": None,
                    "change_pct": None,
                    "ts": points[-1][0],
                    "fetched_at": None,
                    "stale": bool(history.get("stale")),
                    "derived": True,
                }
            else:
                quote_block = None

            if quote_last is not None:
                # A live quote is the card's headline: the backfilled anchors are
                # dated at least a week back, but a fund's NAV can be older than
                # that anchor, and then points[-1] would be the anchor rather than
                # the price being quoted.
                last_value: float | None = quote_last
                as_of: int | None = parse_time(quote.get("ts"))
                if as_of is None and points:
                    as_of = points[-1][0]
            elif points:
                last_value = points[-1][1]
                as_of = points[-1][0]
            else:
                last_value = None
                as_of = None

            item_errors = [
                {"scope": "quote", "message": error["message"]}
                for error in quote_errors
                if error.get("id") == item_id
            ] + [
                {"scope": "series", "message": error["message"]}
                for error in series_errors
                if error.get("id") == item_id
            ]
            series_stale = bool(history.get("stale"))
            quote_stale = bool(quote.get("stale") and quote_last is not None)
            instruments[item_id] = {
                "id": item_id,
                "label": instrument.label,
                "name": instrument.name,
                "isin": instrument.isin,
                "badge": instrument.badge,
                "hint": instrument.hint,
                "currency": quote.get("currency") or instrument.currency,
                "unit_label": instrument.unit_label or quote.get("unit") or "",
                "decimals": instrument.decimals,
                "last": last_value,
                "as_of": as_of,
                "points": chart_points,
                # "upstream" = Onvista's own series; "local" = the samples this
                # service recorded itself; "ledger" = the daily NAV history
                # price-fetcher writes into prices.bean; "daily" = the daily
                # series backfilled from the market data upstream; "anchors" =
                # the dated prices backfilled from performance_values; any
                # combination of those, in that order, is joined with "+" -- the
                # normal state while the chart endpoint is closed; "none" =
                # nothing yet.
                "points_source": points_source,
                "window": window,
                "quote": quote_block,
                # "stale" is about the numbers on the card, not about the chart:
                # one closed history endpoint must not label every price as
                # cached (it is live) -- ``series_stale`` carries that separately.
                "stale": quote_stale or (last_value is None and not points),
                "quote_stale": quote_stale,
                "series_stale": series_stale,
                "errors": item_errors,
            }

        all_errors = [
            {"scope": "quote", "id": error.get("id", ""), "message": error["message"]}
            for error in quote_errors
        ] + [
            {"scope": "series", "id": error.get("id", ""), "message": error["message"]}
            for error in series_errors
        ]
        all_errors.sort(key=lambda error: (error["scope"], error["id"]))
        available_count = sum(
            1 for item in instruments.values() if item["last"] is not None
        )
        stale_count = sum(1 for item in instruments.values() if item["stale"])
        # While a gate is closed the errors above are the same 429 repeated per
        # instrument, so report the cooldown once: the UI can then say "rate
        # limited, next attempt in N minutes" instead of a bare failure count.
        upstream_remaining = _UPSTREAM_GATES.max_remaining()
        upstream_retry_in = (
            int(round(upstream_remaining)) if upstream_remaining > 0 else None
        )
        rate_limited_scopes = _UPSTREAM_GATES.closed_scopes()

        payload: dict[str, Any] = {
            "service": SERVICE_NAME,
            "version": VERSION,
            "generated_at": now_ms(),
            "range": {"key": range_key, "label": RANGES[range_key]["label"]},
            "available_ranges": [
                {"key": key, "label": value["label"]} for key, value in RANGES.items()
            ],
            "tabs": [
                {
                    "id": tab.id,
                    "label": tab.label,
                    "instruments": list(tab.instruments),
                }
                for tab in self.config.tabs
            ],
            "instruments": instruments,
            "source": {
                "name": "Onvista",
                "url": "https://www.onvista.de/",
                "note": (
                    "Public Onvista endpoints; values may be delayed or "
                    "indicative. Not investment advice."
                ),
            },
            "degraded": bool(all_errors),
            "rate_limited": upstream_retry_in is not None,
            "rate_limited_scopes": rate_limited_scopes,
            # 403 means the whole client is refused (all scopes are paused), 429
            # means the named scopes are throttled; the UI words them differently.
            "rate_limited_status": _UPSTREAM_GATES.pause_status(),
            # 1 block = a busy endpoint; several in a row = an endpoint that is
            # closed to this client, which the UI words differently.
            "rate_limited_blocks": _UPSTREAM_GATES.pause_blocks(),
            # The gate already switched to its long (days) window, so the banner
            # must stop promising a retry that cannot succeed.
            "rate_limited_closed": _UPSTREAM_GATES.closed(),
            "upstream_retry_in_seconds": upstream_retry_in,
            "stale": stale_count > 0,
            "errors": all_errors,
            "counts": {
                "instruments": len(instruments),
                "available": available_count,
                "stale": stale_count,
                "errors": len(all_errors),
            },
            # What the chart lines are drawn from.  Onvista closed its history
            # endpoint to anonymous callers, so the parts after "upstream" are the
            # normal state now: the samples this service recorded itself, the fund
            # NAV history in the ledger next door (prices.bean), the daily series
            # backfilled from the market data upstream, and the dated anchors
            # backfilled from performance_values.
            "history": {
                **self.history.stats(),
                "used": local_used,
                "anchors_used": anchors_used,
                "anchors_enabled": ANCHORS_ENABLED,
                "ledger_used": ledger_used,
                "ledger": self.ledger.stats(),
                "daily_used": daily_used,
                "daily_enabled": DAILY_ENABLED,
                "daily": self._daily_stats(),
            },
            "cache": {
                "writable": self.cache.writable,
                "quotes_fetched_at": iso_utc(
                    int(quotes_at * 1000) if quotes_at else None
                ),
                "series_fetched_at": iso_utc(
                    int(series_at * 1000) if series_at else None
                ),
            },
        }
        return payload, (200 if available_count else 503)

    # -- health / lifecycle ----------------------------------------------

    @staticmethod
    def _age_seconds(fetched_at: float) -> float | None:
        return round(max(0.0, time.time() - fetched_at), 1) if fetched_at else None

    def _daily_stats(self) -> dict[str, Any]:
        """What the daily backfill currently holds (DAILY_*).

        ``sources`` maps instrument id to the stored series' stamp, so a card
        whose document was fetched for another symbol (an edited config) is
        visible instead of silently drawing nothing.
        """

        stats = self.history.stats()
        sources = {
            item.id: item.daily.key() for item in self.config.instruments.values() if item.daily
        }
        return {
            "enabled": DAILY_ENABLED,
            "writable": bool(stats.get("writable")),
            "instruments": int(stats.get("daily_instruments") or 0),
            "points": int(stats.get("daily_points") or 0),
            "fetched_at": stats.get("daily_fetched_at"),
            "expected": len(sources),
            "sources": sources,
            "error": self._daily_error,
            "ttl_seconds": int(DAILY_TTL),
        }

    def health(self) -> dict[str, Any]:
        with self._quote_lock:
            quotes = self._quotes
            quotes_state = {
                "cached": bool(quotes.value),
                "age_seconds": self._age_seconds(quotes.fetched_at),
                "fetched_at": iso_utc(
                    int(quotes.fetched_at * 1000) if quotes.fetched_at else None
                ),
                "stale": quotes.stale,
                "errors": len(quotes.errors),
            }
        ranges: dict[str, Any] = {}
        for key in RANGES:
            with self._series_locks[key]:
                snapshot = self._series[key]
                ranges[key] = {
                    "cached": bool(snapshot.value),
                    "age_seconds": self._age_seconds(snapshot.fetched_at),
                    "fetched_at": iso_utc(
                        int(snapshot.fetched_at * 1000) if snapshot.fetched_at else None
                    ),
                    "stale": snapshot.stale,
                    "errors": len(snapshot.errors),
                }
        now = time.time()
        with self._state_lock:
            recent = [
                error
                for error in self._recent_errors
                if now - float(error.get("_epoch", 0)) <= 900
            ]
        return {
            "status": "degraded" if recent else "ok",
            "service": SERVICE_NAME,
            "version": VERSION,
            "uptime_seconds": round(now - self._started_at, 1),
            "instruments": len(self.config.instruments),
            "quotes": quotes_state,
            "ranges": ranges,
            # A closed gate is why requests stop reaching the upstream at all:
            # without it, "no errors for 15 minutes" looks like a healthy feed.
            # ``cache_max_age`` is the TTL floor the upstream asked for last time.
            "upstream": {
                **_UPSTREAM_GATES.state(),
                "cache_max_age": _UPSTREAM_CACHE.state(),
            },
            "cache": {
                "writable": self.cache.writable,
                "directory": str(self.cache.directory),
            },
            # The recorded history is a data source now, not an extra: if this
            # says writable=false the charts have no source of their own left.
            # ``anchors_*`` covers the backfill from performance_values, ``ledger``
            # the fund NAV series read from the price-fetcher's prices.bean and
            # ``daily`` the dense series backfilled from the market data upstream.
            "history": {
                **self.history.stats(),
                "anchors_enabled": ANCHORS_ENABLED,
                "ledger": self.ledger.stats(),
                "daily_enabled": DAILY_ENABLED,
                "daily": self._daily_stats(),
            },
            "last_errors": [
                {key: value for key, value in error.items() if not key.startswith("_")}
                for error in recent[-5:]
            ],
        }

    def prefetch(self) -> None:
        try:
            # Compaction happens here as well as after a poll, so a container
            # that is restarted often still trims its files once a day.
            self.history.maybe_compact()
            # The backfill first: it is what gives the very first dashboard a
            # chart instead of one point per instrument.
            self._refresh_anchors()
            self._refresh_daily()
            self.get_quotes(False)
            self.get_series(DEFAULT_RANGE, False)
            LOG.info("initial data ready")
        except Exception:
            LOG.exception("initial data prefetch failed")

    def sample_loop(self) -> None:
        """Drive the quote poll so the recorded history does not need a visitor.

        ``get_quotes(False)`` answers from the snapshot until it expires, so this
        wakes up often but only reaches Onvista as often as a permanently open
        dashboard would have -- the whole point is that a weekend with nobody
        watching no longer records nothing.  A failure must never end the thread:
        the next wake-up tries again.

        The anchors are refreshed here too, so the daily backfill also happens on
        a box nobody visits.
        """

        while True:
            if self._sampler_stop.wait(SAMPLE_INTERVAL):
                return
            try:
                self.get_quotes(False)
                self._refresh_anchors()
                self._refresh_daily()
                self.history.maybe_compact()
            except Exception:
                LOG.exception("sample loop failed")

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        self._sampler_stop.set()
        self.executor.shutdown(wait=False, cancel_futures=True)
        self.join_pool.shutdown(wait=False, cancel_futures=True)


STATIC_ROUTES = {
    "/": "index.html",
    "/index.html": "index.html",
    "/app.js": "app.js",
    "/styles.css": "styles.css",
    "/favicon.svg": "favicon.svg",
}

CONTENT_TYPES = {
    ".html": "text/html; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".svg": "image/svg+xml",
    ".json": "application/json; charset=utf-8",
    ".map": "application/json; charset=utf-8",
    ".txt": "text/plain; charset=utf-8",
    ".png": "image/png",
    ".ico": "image/x-icon",
}

CSP = (
    "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
    "img-src 'self' data:; connect-src 'self'; font-src 'self'; "
    "object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'"
)


class MarketsHandler(BaseHTTPRequestHandler):
    server_version = f"{SERVICE_NAME}/{VERSION}"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    def _common_headers(self) -> None:
        if self.close_connection:
            # Tells the peer the socket dies with this response (see _drop_body).
            self.send_header("Connection", "close")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header(
            "Permissions-Policy", "geolocation=(), camera=(), microphone=()"
        )
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Content-Security-Policy", CSP)

    def _send_body(
        self,
        status: int,
        body: bytes,
        content_type: str,
        *,
        cache_control: str = "no-store",
        extra_headers: Mapping[str, str] | None = None,
        head_only: bool = False,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache_control)
        self._common_headers()
        for name, value in (extra_headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if not head_only:
            self.wfile.write(body)

    def _json(self, status: int, document: Any, *, head_only: bool = False) -> None:
        body = json.dumps(
            document, ensure_ascii=False, separators=(",", ":"), allow_nan=False
        ).encode("utf-8")
        self._send_body(
            status,
            body,
            "application/json; charset=utf-8",
            cache_control="no-store",
            head_only=head_only,
        )

    def _error(self, status: int, message: str, *, head_only: bool = False) -> None:
        self._json(status, {"error": message}, head_only=head_only)

    def _serve_static(
        self, relative: str, *, cache_control: str = "no-cache", head_only: bool
    ) -> None:
        root = STATIC_DIR.resolve()
        candidate = (root / relative).resolve()
        try:
            candidate.relative_to(root)
        except ValueError:
            self._error(404, "not found", head_only=head_only)
            return
        if not candidate.is_file():
            self._error(404, "not found", head_only=head_only)
            return
        try:
            info = candidate.stat()
            body = candidate.read_bytes()
        except OSError as exc:
            LOG.warning("could not read static file %s: %s", candidate, exc)
            self._error(500, "could not read static file", head_only=head_only)
            return
        etag = f'"{info.st_mtime_ns:x}-{info.st_size:x}"'
        if self.headers.get("If-None-Match") == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", cache_control)
            self._common_headers()
            self.end_headers()
            return
        content_type = CONTENT_TYPES.get(
            candidate.suffix.lower(), "application/octet-stream"
        )
        self._send_body(
            200,
            body,
            content_type,
            cache_control=cache_control,
            extra_headers={"ETag": etag},
            head_only=head_only,
        )

    # -- routing ----------------------------------------------------------

    def do_GET(self) -> None:  # noqa: N802 (BaseHTTPRequestHandler API)
        self._dispatch(head_only=False)

    def do_HEAD(self) -> None:  # noqa: N802
        self._dispatch(head_only=True)

    def do_POST(self) -> None:  # noqa: N802
        self._reject_method()

    def do_PUT(self) -> None:  # noqa: N802
        self._reject_method()

    def do_PATCH(self) -> None:  # noqa: N802
        self._reject_method()

    def do_DELETE(self) -> None:  # noqa: N802
        self._reject_method()

    def do_OPTIONS(self) -> None:  # noqa: N802
        self._reject_method()

    def _reject_method(self) -> None:
        self._drop_body()
        body = json.dumps({"error": "method not allowed"}).encode("utf-8")
        self.send_response(405)
        self.send_header("Allow", "GET, HEAD")
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._common_headers()
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _drop_body(self) -> None:
        """Nothing here reads a request body, so never leave one in the socket.

        With `protocol_version = HTTP/1.1` the connection is kept alive, so an
        unread body would be parsed as the *next* request on the same socket.
        Reproduced before this guard existed: `POST /api/dashboard` with
        `Content-Length` answered `405` and then served the body's smuggled
        `GET /api/healthz`. Draining is not an option (the length is
        attacker-controlled), so the connection is closed instead.
        """
        if (self.headers.get("Transfer-Encoding") or "").strip():
            self.close_connection = True
            return
        length = (self.headers.get("Content-Length") or "").strip()
        if length and length != "0":
            self.close_connection = True

    def _dispatch(self, *, head_only: bool) -> None:
        try:
            self._drop_body()
            self._route(head_only=head_only)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception:
            LOG.exception("request failed: %s", self.path)
            try:
                self._error(500, "internal server error", head_only=head_only)
            except Exception:
                pass

    def _route(self, *, head_only: bool) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path or "/"

        if path == "/api/healthz":
            data = getattr(self.server, "data", None)
            if data is None:
                self._error(503, "data layer not ready", head_only=head_only)
                return
            self._json(200, data.health(), head_only=head_only)
            return

        if path == "/api/dashboard":
            data = getattr(self.server, "data", None)
            if data is None:
                self._error(503, "data layer not ready", head_only=head_only)
                return
            params = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
            requested = params.get("range", [DEFAULT_RANGE])
            if len(requested) != 1:
                self._error(400, "range must be given once", head_only=head_only)
                return
            range_key = requested[0]
            if range_key not in RANGES:
                self._json(
                    400,
                    {
                        "error": f"unknown range {range_key!r}",
                        "available": list(RANGES),
                    },
                    head_only=head_only,
                )
                return
            force = params.get("refresh", ["0"])[0].strip().lower() in {
                "1",
                "true",
                "yes",
                "on",
            }
            try:
                payload, status = data.dashboard(range_key, force)
            except KeyError:
                self._error(400, "unknown range", head_only=head_only)
                return
            self._json(status, payload, head_only=head_only)
            return

        if path.startswith("/api/"):
            self._error(404, "unknown endpoint", head_only=head_only)
            return

        if path == "/robots.txt":
            self._send_body(
                200,
                b"User-agent: *\nDisallow: /\n",
                "text/plain; charset=utf-8",
                cache_control="public, max-age=3600",
                head_only=head_only,
            )
            return

        if path.startswith("/vendor/"):
            relative = path[len("/vendor/") :]
            if not relative or ".." in Path(relative).parts:
                self._error(404, "not found", head_only=head_only)
                return

            self._serve_static(
                str(Path("vendor") / relative),
                cache_control="no-cache",
                head_only=head_only,
            )
            return

        if path in STATIC_ROUTES:
            self._serve_static(STATIC_ROUTES[path], head_only=head_only)
            return

        self._error(404, "not found", head_only=head_only)

    def log_request(self, code: Any = "-", size: Any = "-") -> None:
        if self.path.startswith("/api/"):
            LOG.info("%s %s -> %s", self.address_string(), self.path, code)
        else:
            LOG.debug("%s %s -> %s", self.address_string(), self.path, code)


USAGE = """usage: server.py [--check-config] [--version]

Environment:
  MARKETS_CONFIG              instruments.json path (default: ./instruments.json)
  MARKETS_CACHE_DIR           writable cache directory (default: ./cache)
  MARKETS_BIND                listen address (default: 0.0.0.0)
  MARKETS_PORT                listen port (default: 8080)
  MARKETS_PREFER_IPV4         1 (default) or 0
  MARKETS_UPSTREAM_TIMEOUT    per-request timeout in seconds (default: 8)
  MARKETS_UPSTREAM_WORKERS    concurrent upstream requests (default: 8)
  MARKETS_UPSTREAM_MIN_INTERVAL  minimum spacing between request starts (default: 0.1)
  MARKETS_RATE_LIMIT_COOLDOWN    first pause after an HTTP 429, in seconds
                              (default: 900, raised to the 900 s minimum)
  MARKETS_RATE_LIMIT_MAX_COOLDOWN  cap for repeated 429s, in seconds (default: 14400)
  MARKETS_RATE_LIMIT_JITTER   extra random fraction on each cooldown (default: 0.1)
  MARKETS_CLOSED_AFTER_BLOCKS how many consecutive 429 cooldowns mean "this
                              endpoint is closed, not busy"; past it the pause
                              becomes MARKETS_CLOSED_COOLDOWN, 0 disables
                              (default: 3)
  MARKETS_CLOSED_COOLDOWN     the long pause for a closed endpoint, in seconds,
                              never shorter than the cap above (default: 604800,
                              i.e. one probe a week)
  MARKETS_FORBIDDEN_COOLDOWN  pause for every endpoint after an HTTP 403
                              (default: 3600)
  MARKETS_FORBIDDEN_MAX_COOLDOWN  cap for repeated 403s, in seconds (default: 28800)
  MARKETS_RATE_LIMIT_SLOWDOWN request spacing multiplier while recovering from
                              a cooldown (default: 4)
  MARKETS_RATE_LIMIT_RECOVERY seconds the slowed spacing lasts (default: 600)
  MARKETS_UPSTREAM_MAX_AGE_CAP  cap for honouring Cache-Control: max-age as a
                              TTL floor, 0 disables it (default: 1800)
  MARKETS_TRANSIENT_BACKOFF   first retry delay for 5xx/network errors, in
                              seconds, doubled + jittered on later attempts
                              (default: 1)
  MARKETS_REQUEST_DEADLINE    max seconds a dashboard build waits for upstream (default: 20)
  MARKETS_QUOTE_TTL           quote cache lifetime in seconds (default: 300)
  MARKETS_STATE_DIR           directory for the chart history this service
                              records itself and the dated anchors it backfills
                              (default: MARKETS_CACHE_DIR, i.e. the tmpfs; the
                              compose file mounts /state here)
  MARKETS_HISTORY_ENABLED     1 (default) or 0 to stop recording that history
  MARKETS_HISTORY_MIN_INTERVAL  seconds between two recorded samples (default: 240)
  MARKETS_ANCHORS_ENABLED     1 (default) or 0 to stop the dated-anchor backfill
                              (performance_values, still open) that gives every
                              range a shape before enough samples exist
  MARKETS_ANCHOR_TTL          seconds between two anchor refetches (default: 86400)
  MARKETS_LOG_LEVEL           DEBUG, INFO (default), WARNING, ...
"""

REQUIRED_STATIC = (
    "index.html",
    "app.js",
    "styles.css",
    "favicon.svg",
    "vendor/chart.umd.min.js",
)


def missing_static_files() -> list[str]:
    return [name for name in REQUIRED_STATIC if not (STATIC_DIR / name).is_file()]


def _handle_signal(signum: int, frame: Any) -> None:
    LOG.info("received signal %s; shutting down", signum)
    raise KeyboardInterrupt


def main(argv: list[str] | None = None) -> int:
    arguments = list(sys.argv[1:] if argv is None else argv)
    logging.basicConfig(
        level=_env_str("MARKETS_LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        stream=sys.stdout,
    )

    if "--help" in arguments or "-h" in arguments:
        print(USAGE, end="")
        return 0
    if "--version" in arguments:
        print(f"{SERVICE_NAME} {VERSION}")
        return 0
    unknown = [item for item in arguments if item != "--check-config"]
    if unknown:
        print(f"unknown argument(s): {' '.join(unknown)}", file=sys.stderr)
        print(USAGE, end="", file=sys.stderr)
        return 2

    try:
        config = load_config(CONFIG_PATH)
    except ConfigError as exc:
        print(f"configuration error: {exc}", file=sys.stderr)
        return 2

    missing = missing_static_files()
    if missing:
        print(f"missing static file(s): {', '.join(missing)}", file=sys.stderr)
        return 2

    if "--check-config" in arguments:
        print(
            f"ok: {len(config.instruments)} instruments, {len(config.tabs)} tab(s); "
            f"config={CONFIG_PATH}"
        )
        return 0

    if PREFER_IPV4:
        prefer_ipv4()
    if hasattr(os, "geteuid") and os.geteuid() == 0:
        LOG.warning("running as root; the container image uses uid 10001")

    cache = DiskCache(CACHE_DIR)
    data = MarketData(config, cache)
    try:
        server = ThreadingHTTPServer((BIND_ADDRESS, LISTEN_PORT), MarketsHandler)
    except OSError as exc:
        LOG.error("cannot bind %s:%s: %s", BIND_ADDRESS, LISTEN_PORT, exc)
        data.close()
        return 1
    server.daemon_threads = True
    server.request_queue_size = 64
    server.data = data  # type: ignore[attr-defined]

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)
    threading.Thread(
        target=data.prefetch, name="markets-prefetch", daemon=True
    ).start()
    # The quote-poll timer: without it a chart only grows while somebody has the
    # dashboard open (see SAMPLE_INTERVAL).
    if SAMPLE_INTERVAL > 0:
        threading.Thread(
            target=data.sample_loop, name="markets-sampler", daemon=True
        ).start()

    LOG.info(
        "%s %s listening on http://%s:%s (config=%s cache=%s state=%s ledger=%s)",
        SERVICE_NAME,
        VERSION,
        BIND_ADDRESS,
        LISTEN_PORT,
        CONFIG_PATH,
        CACHE_DIR,
        data.history.directory,
        data.ledger.path,
    )
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        LOG.info("shutdown requested")
    finally:
        server.server_close()
        data.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
