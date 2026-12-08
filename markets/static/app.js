/* Markets dashboard front-end.
 *
 * CSP is `script-src 'self'`, so everything lives here: no inline handlers and
 * no inline <script>. All payload strings are inserted with textContent, never
 * innerHTML — labels/names come from instruments.json and upstream.
 */
"use strict";

(function () {
  const PALETTE = [
    "#4f9cf9",
    "#37c98a",
    "#e8b44a",
    "#c084fc",
    "#f97362",
    "#38bdf8",
    "#f472b6",
  ];

  const REFRESH_MS = 5 * 60 * 1000;

  const FALLBACK_RANGES = [
    { key: "1w", label: "1W" },
    { key: "1m", label: "1M" },
    { key: "3m", label: "3M" },
    { key: "6m", label: "6M" },
    { key: "1y", label: "1Y" },
    { key: "5y", label: "5Y" },
    { key: "max", label: "MAX" },
  ];

  /* Nominal length of each Onvista range in days. Its windows are trailing
   * ("M1" is four weeks, not a calendar month) and a series starts at the first
   * tick *at or after* the cut-off, so a card's percentage is measured between
   * the first and the last point of the line, not from a calendar date. These
   * numbers only drive the "shorter than its label" hint below. */
  const RANGE_NOMINAL_DAYS = {
    "1w": 7,
    "1m": 28,
    "3m": 91,
    "6m": 182,
    "1y": 365,
    "5y": 1826,
  };

  /* Chart.js needs a date adapter for a time axis; a linear axis over epoch ms
   * needs nothing but the tick formatter below. */
  const TICK_OPTIONS = {
    "1w": { month: "short", day: "numeric" },
    "1m": { month: "short", day: "numeric" },
    "3m": { month: "short", day: "numeric" },
    "6m": { month: "short", year: "2-digit" },
    "1y": { month: "short" },
    "5y": { year: "numeric" },
    max: { year: "numeric" },
  };

  const els = {
    subtitle: document.getElementById("subtitle"),
    ranges: document.getElementById("ranges"),
    tabs: document.getElementById("tabs"),
    cards: document.getElementById("cards"),
    notice: document.getElementById("notice"),
    refresh: document.getElementById("refresh"),
    source: document.getElementById("source"),
    generated: document.getElementById("generated"),
  };

  const state = {
    range: "1m",
    tab: null,
    payload: null,
    charts: [],
    controller: null,
    requestId: 0,
    loading: false,
    lastLoadedAt: 0,
    timer: null,
  };

  // ---------------------------------------------------------------- helpers

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined && text !== null) node.textContent = String(text);
    return node;
  }

  function storeGet(key) {
    try {
      return window.localStorage.getItem(key);
    } catch (err) {
      return null;
    }
  }

  function storeSet(key, value) {
    try {
      window.localStorage.setItem(key, value);
    } catch (err) {
      /* private mode / storage disabled: state still lives in the URL */
    }
  }

  const numberFormats = new Map();

  function numberFormat(decimals) {
    const key = String(decimals);
    if (!numberFormats.has(key)) {
      numberFormats.set(
        key,
        new Intl.NumberFormat(undefined, {
          minimumFractionDigits: decimals,
          maximumFractionDigits: decimals,
        })
      );
    }
    return numberFormats.get(key);
  }

  function formatNumber(value, decimals) {
    if (typeof value !== "number" || !Number.isFinite(value)) return "\u2014";
    return numberFormat(decimals).format(value);
  }

  function formatSigned(value, decimals) {
    if (typeof value !== "number" || !Number.isFinite(value)) return "\u2014";
    const body = numberFormat(decimals).format(Math.abs(value));
    if (value > 0) return "+" + body;
    if (value < 0) return "\u2212" + body;
    return "0";
  }

  function formatPct(value) {
    if (typeof value !== "number" || !Number.isFinite(value)) return "\u2014";
    return formatSigned(value, 2) + "\u00a0%";
  }

  function tickFormatter(rangeKey) {
    const options = TICK_OPTIONS[rangeKey] || TICK_OPTIONS["1m"];
    const format = new Intl.DateTimeFormat(undefined, options);
    return (value) => format.format(new Date(value));
  }

  function dateTimeFormat(withTime) {
    return new Intl.DateTimeFormat(
      undefined,
      withTime
        ? { dateStyle: "medium", timeStyle: "short" }
        : { dateStyle: "medium" }
    );
  }

  function formatDateTime(ms, withTime) {
    if (typeof ms !== "number" || !Number.isFinite(ms)) return "";
    return dateTimeFormat(withTime !== false).format(new Date(ms));
  }

  function timeAgo(ms) {
    if (typeof ms !== "number" || !Number.isFinite(ms)) return "";
    const diff = Date.now() - ms;
    if (diff < 45 * 1000) return "just now";
    const minutes = Math.round(diff / 60000);
    if (minutes < 60) return minutes + " min ago";
    const hours = Math.round(minutes / 60);
    if (hours < 36) return hours + " h ago";
    return Math.round(hours / 24) + " d ago";
  }

  /* The chart history this service records itself (HistoryStore in server.py),
   * the fund NAV history the price-fetcher keeps in the ledger next door
   * (prices.bean) and the dated anchors fetched from performance_values (still
   * open).  Onvista answers 429 to anonymous callers on its chart endpoint, so a
   * card's line is built from whichever of those three exist.
   * Payload block: {enabled, writable, directory, instruments, samples,
   * stored_since, compacted_at, anchor_instruments, anchors_fetched_at, used,
   * anchors_used, anchors_enabled, ledger_used, ledger{available,...}}. */
  function historyInfo() {
    const payload = state.payload || {};
    return payload.history || {};
  }

  /* "a", "a and b", "a, b and c" -- the notes below list up to three sources. */
  function listPhrases(parts) {
    if (parts.length <= 1) return parts.join("");
    return parts.slice(0, -1).join(", ") + " and " + parts[parts.length - 1];
  }

  function historySince() {
    const stamp = historyInfo().stored_since;
    const ms = stamp ? Date.parse(stamp) : NaN;
    return Number.isFinite(ms) ? formatDateTime(ms, false) : "";
  }

  /* What the withdrawn-endpoint banner adds once there is a line to show: the
   * charts are not empty, they just use the samples written here, the fund NAV
   * history read from the ledger, the daily series backfilled from the market
   * data upstream and/or the dated anchors backfilled from performance_values. */
  function recordedNote() {
    const history = historyInfo();
    const since = historySince();
    const recorded = Number(history.instruments) > 0;
    const backfilled = history.anchors_used === true;
    const ledger = history.ledger_used === true;
    const daily = history.daily_used === true;
    if (!recorded && !backfilled && !ledger && !daily) return "";
    const parts = [];
    if (recorded) {
      parts.push(
        "the price samples this dashboard recorded itself" +
          (since ? " since " + since : "")
      );
    }
    if (ledger) {
      parts.push("the fund NAV history price-fetcher writes into prices.bean");
    }
    if (daily) {
      parts.push("the daily market history backfilled from Yahoo Finance");
    }
    if (backfilled) {
      parts.push("Onvista's dated price anchors (1W\u20261Y)");
    }
    if (!recorded && !ledger && !daily) {
      return (
        " The charts are drawn from " +
        listPhrases(parts) +
        " \u2014 nothing has been recorded here yet."
      );
    }
    return " The charts are drawn from " + listPhrases(parts) + ".";
  }

  function setNotice(message, kind) {
    if (!message) {
      els.notice.hidden = true;
      els.notice.textContent = "";
      els.notice.className = "notice";
      return;
    }
    els.notice.hidden = false;
    els.notice.className = "notice " + (kind === "error" ? "notice-error" : "");
    els.notice.textContent = message;
  }

  // ------------------------------------------------------------ URL / state

  function readInitialState() {
    const params = new URLSearchParams(window.location.search);
    state.range = params.get("range") || storeGet("markets.range") || "1m";
    state.tab = params.get("tab") || storeGet("markets.tab") || null;
    if (!FALLBACK_RANGES.some((entry) => entry.key === state.range)) {
      state.range = "1m";
    }
  }

  function syncUrl() {
    const params = new URLSearchParams();
    params.set("range", state.range);
    if (state.tab) params.set("tab", state.tab);
    const url = window.location.pathname + "?" + params.toString();
    window.history.replaceState(null, "", url);
    storeSet("markets.range", state.range);
    if (state.tab) storeSet("markets.tab", state.tab);
  }

  // ---------------------------------------------------------------- loading

  function setLoading(loading) {
    state.loading = loading;
    document.body.classList.toggle("is-loading", loading);
    els.cards.setAttribute("aria-busy", loading ? "true" : "false");
  }

  async function fetchDashboard(force) {
    const token = ++state.requestId;
    if (state.controller) state.controller.abort();
    const controller = new AbortController();
    state.controller = controller;
    setLoading(true);

    const query = new URLSearchParams({ range: state.range });
    if (force) query.set("refresh", "1");

    try {
      const response = await fetch("/api/dashboard?" + query.toString(), {
        signal: controller.signal,
        headers: { Accept: "application/json" },
        cache: "no-store",
      });
      const payload = await response.json().catch(() => null);
      if (token !== state.requestId) return;
      if (!payload || typeof payload !== "object" || !payload.instruments) {
        throw new Error("HTTP " + response.status + " without a dashboard payload");
      }
      applyPayload(payload, response.status);
    } catch (err) {
      if (err && err.name === "AbortError") return;
      if (token !== state.requestId) return;
      const message = err && err.message ? err.message : String(err);
      setNotice("Could not load market data: " + message, "error");
      els.subtitle.textContent =
        "Update failed \u2014 showing the last successful load";
    } finally {
      if (token === state.requestId) setLoading(false);
    }
  }

  function applyPayload(payload, status) {
    state.payload = payload;
    state.lastLoadedAt = Date.now();

    const tabs = Array.isArray(payload.tabs) ? payload.tabs : [];
    if (!state.tab || !tabs.some((tab) => tab.id === state.tab)) {
      state.tab = tabs.length ? tabs[0].id : null;
    }

    renderRanges(payload.available_ranges);
    renderTabs(tabs);
    renderCards();
    renderMeta(payload, status);
    syncUrl();
  }

  // ------------------------------------------------------------- navigation

  function renderRanges(ranges) {
    const list =
      Array.isArray(ranges) && ranges.length ? ranges : FALLBACK_RANGES;
    els.ranges.replaceChildren(
      ...list.map((entry) => {
        const button = el("button", "range", entry.label);
        button.type = "button";
        button.dataset.range = entry.key;
        button.setAttribute(
          "aria-pressed",
          entry.key === state.range ? "true" : "false"
        );
        return button;
      })
    );
  }

  function renderTabs(tabs) {
    els.tabs.replaceChildren(
      ...tabs.map((tab) => {
        const selected = tab.id === state.tab;
        const button = el("button", "tab");
        button.type = "button";
        button.dataset.tab = tab.id;
        button.id = "tab-" + tab.id;
        button.setAttribute("role", "tab");
        button.setAttribute("aria-selected", selected ? "true" : "false");
        button.setAttribute("aria-controls", "cards");
        button.tabIndex = selected ? 0 : -1;
        button.append(el("span", "tab-label", tab.label));
        const count = Array.isArray(tab.instruments)
          ? tab.instruments.length
          : 0;
        if (count) button.append(el("span", "tab-count", String(count)));
        return button;
      })
    );
  }

  function selectTab(id) {
    if (!id || id === state.tab) return;
    state.tab = id;
    if (state.payload) renderTabs(state.payload.tabs);
    renderCards();
    syncUrl();
  }

  function onTabKeydown(event) {
    const moves = {
      ArrowRight: 1,
      ArrowLeft: -1,
      Home: "first",
      End: "last",
    };
    if (!(event.key in moves)) return;
    const tabs = Array.from(els.tabs.querySelectorAll("button[data-tab]"));
    const current = tabs.indexOf(document.activeElement);
    if (current < 0 || !tabs.length) return;
    event.preventDefault();
    const move = moves[event.key];
    const next =
      move === "first"
        ? 0
        : move === "last"
        ? tabs.length - 1
        : (current + move + tabs.length) % tabs.length;
    const id = tabs[next].dataset.tab;
    selectTab(id);
    const fresh = els.tabs.querySelector('button[data-tab="' + id + '"]');
    if (fresh) fresh.focus();
  }

  // ------------------------------------------------------------------ meta

  function rangeLabel() {
    if (state.payload && state.payload.range && state.payload.range.label) {
      return state.payload.range.label;
    }
    return state.range.toUpperCase();
  }

  /* Span a card's window percentage really covers. A range is called out when
   * the series is much shorter than its label promises (the iShares S-class
   * funds only launched on 2025-08-21, so their 5Y and MAX charts are about 15
   * months of history); the title always carries the exact dates. A month of
   * slack absorbs weekends, holidays and the funds' one-day NAV lag. A line
   * drawn from the samples recorded here (points_source "local") starts at the
   * first sample by definition, so it is always called out. */
  function windowCoverage(item) {
    const windowStats = item.window || {};
    const first = windowStats.first_ts;
    const last = windowStats.last_ts;
    if (typeof first !== "number" || typeof last !== "number") {
      return { suffix: "", title: "Change over the selected window" };
    }
    const local = item.points_source === "local";
    const days = (last - first) / 86400000;
    const rangeKey =
      state.payload && state.payload.range
        ? state.payload.range.key
        : state.range;
    const nominal = RANGE_NOMINAL_DAYS[rangeKey];
    const truncated = local || (typeof nominal === "number" && days < nominal - 30);
    return {
      suffix:
        rangeKey === "max" || truncated
          ? "since " + formatDateTime(first, false)
          : "",
      title:
        "Change from " +
        formatDateTime(first, false) +
        " to " +
        formatDateTime(last, false) +
        " (" +
        Math.round(days) +
        " days covered)" +
        (local
          ? "\nThe upstream chart endpoint is closed to anonymous clients, so " +
            "this line is drawn from the price samples this dashboard recorded " +
            "itself."
          : ""),
    };
  }

  function renderMeta(payload, status) {
    const counts = payload.counts || {};
    const parts = [];
    if (typeof counts.available === "number") {
      parts.push(counts.available + "/" + counts.instruments + " priced");
    }
    parts.push("window " + rangeLabel());
    const cache = payload.cache || {};
    if (cache.quotes_fetched_at) {
      const stamp = Date.parse(cache.quotes_fetched_at);
      if (Number.isFinite(stamp)) parts.push("quotes " + timeAgo(stamp));
    }
    els.subtitle.textContent = parts.join(" \u00b7 ");

    if (payload.source && payload.source.name) {
      els.source.textContent = "Source: " + payload.source.name;
    }
    els.generated.textContent = payload.generated_at
      ? "Updated " + formatDateTime(payload.generated_at, true)
      : "";

    // A closed history endpoint answers 429 on every single load, so the banner
    // used to be permanent: "N requests failed" about a source the charts
    // already work around, on cards that were drawing a line.  Only speak up
    // when a card is actually missing something -- no line, or no price -- and
    // let each card's chip carry the rest (the 429 state stays in /api/healthz).
    const missing = Object.values(payload.instruments || {}).filter(
      (item) => !Array.isArray(item.points) || item.points.length < 2
    ).length;

    if (status === 503) {
      setNotice(
        "No instrument could be priced right now \u2014 the upstream source " +
          "is unreachable and there is no cached data yet.",
        "error"
      );
    } else if (!missing) {
      setNotice("");
    } else if (payload.rate_limited) {
      // 429 = a throttled endpoint, 403 = the upstream refuses this client. Both
      // make the service back off on its own (RateLimitGate in server.py) while
      // it keeps serving cached values, so say that rather than repeating
      // "N requests failed" every 5 minutes.
      const scopes = Array.isArray(payload.rate_limited_scopes)
        ? payload.rate_limited_scopes
        : [];
      const labels = {
        series: "chart history",
        quotes: "price quotes",
        anchors: "price anchors",
      };
      const what =
        scopes.length === 1 && labels[scopes[0]] ? labels[scopes[0]] : "requests";
      const forbidden = Number(payload.rate_limited_status) === 403;
      const waitMin = Math.max(
        1,
        Math.round((Number(payload.upstream_retry_in_seconds) || 0) / 60)
      );
      // A closed endpoint waits in days, and "next attempt in 10080 min" reads
      // like a bug: name the unit the gate actually chose.
      const waitDays = Math.round(waitMin / 1440);
      const wait =
        waitMin >= 1440
          ? waitDays + (waitDays === 1 ? " day" : " days")
          : waitMin + " min";
      // A 429 that survives cooldown after cooldown is not a busy endpoint. An
      // endpoint closed to anonymous clients (Onvista's history API did that on
      // 2026-12-04) keeps answering 429 until the vendor reopens it, so "next
      // attempt in N min" would promise a recovery that never comes. Only the
      // series scope can sit in that state while the price cards keep working.
      const blocks = Number(payload.rate_limited_blocks) || 0;
      // rate_limited_closed is the gate's own verdict (it has switched to the long
      // window); blocks >= 3 is the same conclusion derived from the streak, kept
      // for a payload from an older build.
      const withdrawn =
        !forbidden &&
        (payload.rate_limited_closed === true ||
          (blocks >= 3 && scopes.length === 1 && scopes[0] === "series"));
      let message;
      if (withdrawn) {
        message =
          "The upstream source answers HTTP 429 for " +
          what +
          " to every anonymous client (" +
          blocks +
          " times in a row), so the endpoint is closed rather than busy " +
          "\u2014 this cannot be cleared from this dashboard. Price cards and " +
          "the recorded history keep updating; the next probe is in about " +
          wait +
          ".";
      } else {
        message =
          (forbidden
            ? "The upstream source is refusing this client (HTTP 403)"
            : "The upstream source is rate-limiting " + what + " (HTTP 429)") +
          " \u2014 cached values are shown. Next attempt in about " + wait + ".";
      }
      if (withdrawn) message += recordedNote();
      setNotice(message, "warn");
    } else if (payload.degraded) {
      const failed = Array.isArray(payload.errors) ? payload.errors.length : 0;
      setNotice(
        failed +
          " upstream request(s) failed \u2014 cached values are shown where " +
          "available.",
        "warn"
      );
    } else if (payload.stale) {
      setNotice(
        "Some values are served from the local cache and may be behind the market.",
        "warn"
      );
    } else {
      setNotice("");
    }
  }

  // ----------------------------------------------------------------- cards

  let renderToken = 0;

  function renderCards() {
    const token = ++renderToken;
    destroyCharts();
    els.cards.replaceChildren();

    const payload = state.payload;
    if (!payload) return;

    const tabs = Array.isArray(payload.tabs) ? payload.tabs : [];
    const tab = tabs.find((entry) => entry.id === state.tab);
    const instruments = payload.instruments || {};
    const ids =
      tab && Array.isArray(tab.instruments)
        ? tab.instruments
        : Object.keys(instruments);

    const pending = [];
    ids.forEach((id, index) => {
      const item = instruments[id];
      if (item) els.cards.append(buildCard(item, index, pending));
    });

    /* Chart.js measures its container, so the canvases must be laid out first. */
    window.requestAnimationFrame(() => {
      if (token !== renderToken) return;
      pending.forEach((entry) =>
        createChart(entry.canvas, entry.item, entry.color)
      );
    });
  }

  function buildCard(item, index, pending) {
    const decimals = Number.isInteger(item.decimals) ? item.decimals : 2;
    const color = PALETTE[index % PALETTE.length];

    const card = el("article", "card");
    card.dataset.id = item.id;

    const head = el("header", "card-head");
    const titleRow = el("div", "card-title");
    titleRow.append(el("span", "card-label", item.label || item.id));
    if (item.badge) titleRow.append(el("span", "badge", item.badge));

    const chips = el("span", "chips");
    if (item.stale) {
      const chip = el("span", "chip chip-stale", "cached");
      chip.title = "Served from the local cache";
      chips.append(chip);
    }
    const source = item.points_source || "";
    const sourceParts = source
      .split("+")
      .filter((part) => part && part !== "upstream" && part !== "none");
    if (sourceParts.length) {
      // Not a warning: the upstream chart endpoint answers 429 to anonymous
      // callers, so the chip names the parts the line is really built from --
      // the samples recorded on each poll, the fund NAV history in the ledger
      // next door, the daily series backfilled from the market data upstream
      // and/or the dated anchors fetched from performance_values.  The labels
      // stay short because three of them can share one card header.
      const since = historySince();
      const labels = {
        local: "local",
        ledger: "fund NAV",
        daily: "daily",
        anchors: "anchors",
      };
      const details = {
        local:
          "the price samples this dashboard recorded itself" +
          (since ? " since " + since : ""),
        ledger:
          "the daily NAV history price-fetcher writes into the fund ledger " +
          "(prices.bean)",
        daily:
          "the daily close series backfilled from Yahoo Finance (five years of " +
          "daily closes, refetched a few times a day at most)",
        anchors:
          "Onvista's dated price anchors (1W\u20261Y, from performance_values, " +
          "which is still open)",
      };
      const text = sourceParts.map((part) => labels[part] || part).join(" + ");
      let title =
        "The upstream chart endpoint is closed to anonymous clients, so this " +
        "line is drawn from " +
        listPhrases(sourceParts.map((part) => details[part] || part)) +
        ".";
      if (sourceParts.length === 1 && sourceParts[0] === "anchors") {
        title =
          "Nothing has been recorded here for this window yet, so the line is " +
          "built from " +
          details.anchors +
          ".";
      }
      const chip = el("span", "chip chip-local", text);
      chip.title = title;
      chips.append(chip);
    }
    if (Array.isArray(item.errors) && item.errors.length) {
      const count = item.errors.length;
      const chip = el(
        "span",
        "chip chip-error",
        count + (count === 1 ? " error" : " errors")
      );
      chip.title = item.errors
        .map((entry) => entry.scope + ": " + entry.message)
        .join("\n");
      chips.append(chip);
    }
    if (chips.childElementCount) titleRow.append(chips);
    head.append(titleRow);

    if (item.name && item.name !== item.label) {
      head.append(el("p", "card-name", item.name));
    }

    const valueRow = el("p", "card-value");
    valueRow.append(
      el("span", "value-number", formatNumber(item.last, decimals))
    );
    if (item.unit_label) {
      valueRow.append(el("span", "value-unit", item.unit_label));
    }
    head.append(valueRow);

    const delta = buildDelta(item, decimals);
    if (delta) head.append(delta);
    card.append(head);

    const wrap = el("div", "chart-wrap");
    const points = Array.isArray(item.points) ? item.points : [];
    if (points.length < 2) {
      const history = historyInfo();
      const daily = history.daily || {};
      const backfilled =
        Number(history.anchor_instruments) > 0 ||
        (history.ledger && history.ledger.available === true) ||
        Number(daily.points) > 0;
      let text = "No chart data";
      let hint = "The upstream source returned no series for this window.";
      if (history.enabled === false) {
        hint = "Chart history recording is disabled (MARKETS_HISTORY_ENABLED=0).";
      } else if (history.writable) {
        // The line is built from the samples this service records, the fund NAV
        // history in the ledger next door, the daily series backfilled from the
        // market data upstream and the anchors, so a fresh deployment
        // legitimately has nothing to draw yet.
        text = backfilled
          ? "No line in this window"
          : "Recording history \u2014 no line yet";
        hint = backfilled
          ? "Neither the daily series, the dated anchors nor the fund ledger " +
            "have a point inside this window, and the recorded series is still " +
            "shorter; it grows with every price poll."
          : history.anchors_enabled === false
            ? "The anchor backfill is off (MARKETS_ANCHORS_ENABLED=0); the first " +
              "sample is written by the next successful price poll."
            : "The first sample is written by the next successful price poll " +
              "(one every few minutes).";
      }
      const empty = el("p", "chart-empty", text);
      empty.title = hint;
      wrap.append(empty);
    } else {
      const canvas = document.createElement("canvas");
      canvas.dataset.chartId = item.id;
      canvas.setAttribute("role", "img");
      canvas.setAttribute(
        "aria-label",
        (item.label || item.id) + " \u2014 " + rangeLabel() + " chart"
      );
      wrap.append(canvas);
      pending.push({ canvas: canvas, item: item, color: color });
    }
    card.append(wrap);

    const foot = el("footer", "card-foot");
    foot.append(el("span", "foot-hint", item.hint || item.isin || ""));

    if (item.window && typeof item.window.change_pct === "number") {
      const pct = item.window.change_pct;
      const cls = pct > 0 ? "up" : pct < 0 ? "down" : "flat";
      const coverage = windowCoverage(item);
      const text =
        rangeLabel() +
        " " +
        formatPct(pct) +
        (coverage.suffix ? " \u00b7 " + coverage.suffix : "");
      const stat = el("span", "foot-window " + cls, text);
      stat.title = coverage.title;
      foot.append(stat);
    }

    const asOf =
      typeof item.as_of === "number"
        ? item.as_of
        : item.quote && typeof item.quote.ts === "number"
        ? item.quote.ts
        : null;
    if (asOf !== null) {
      const stamp = el("span", "foot-asof", "as of " + timeAgo(asOf));
      stamp.title = formatDateTime(asOf, true);
      foot.append(stamp);
    }
    card.append(foot);

    return card;
  }

  function buildDelta(item, decimals) {
    const quote = item.quote || {};
    let change = quote.change;
    let pct = quote.change_pct;
    let scope = "today";

    if (
      !(typeof change === "number" && Number.isFinite(change)) &&
      !(typeof pct === "number" && Number.isFinite(pct)) &&
      item.window
    ) {
      change = item.window.change;
      pct = item.window.change_pct;
      scope = rangeLabel().toLowerCase();
    }
    const hasChange = typeof change === "number" && Number.isFinite(change);
    const hasPct = typeof pct === "number" && Number.isFinite(pct);
    if (!hasChange && !hasPct) return null;

    const direction = hasPct ? pct : change;
    const cls = direction > 0 ? "up" : direction < 0 ? "down" : "flat";
    const arrow = cls === "up" ? "\u25b2" : cls === "down" ? "\u25bc" : "\u25cf";

    const parts = [];
    if (hasChange) parts.push(formatSigned(change, decimals));
    if (hasPct) parts.push("(" + formatPct(pct) + ")");

    const row = el("p", "card-delta " + cls);
    row.append(
      el("span", "delta-arrow", arrow),
      el("span", "delta-value", parts.join(" ")),
      el("span", "delta-scope", scope)
    );
    if (quote.derived) {
      row.title = "Derived from the window series (no live quote available)";
    }
    return row;
  }

  // ---------------------------------------------------------------- charts

  const compactFormat = new Intl.NumberFormat(undefined, {
    notation: "compact",
    maximumFractionDigits: 1,
  });

  function hexToRgba(hex, alpha) {
    const value = hex.replace("#", "");
    const number = parseInt(value, 16);
    const red = (number >> 16) & 255;
    const green = (number >> 8) & 255;
    const blue = number & 255;
    return "rgba(" + red + "," + green + "," + blue + "," + alpha + ")";
  }

  function destroyCharts() {
    state.charts.forEach((chart) => {
      try {
        chart.destroy();
      } catch (err) {
        /* a chart whose canvas is already gone */
      }
    });
    state.charts = [];
  }

  function createChart(canvas, item, color) {
    if (typeof window.Chart === "undefined") {
      const wrap = canvas.parentNode;
      canvas.remove();
      if (wrap) wrap.append(el("p", "chart-empty", "Chart library unavailable"));
      return;
    }

    const points = (Array.isArray(item.points) ? item.points : []).filter(
      (point) => Array.isArray(point) && Number.isFinite(point[0]) && Number.isFinite(point[1])
    );
    if (points.length < 2) return;

    const decimals = Number.isInteger(item.decimals) ? item.decimals : 2;
    const valueFormat = numberFormat(decimals);
    const unit = item.unit_label || item.currency || "";
    const axisTick = (value) =>
      Math.abs(value) >= 10000
        ? compactFormat.format(value)
        : valueFormat.format(value);
    const formatTick = tickFormatter(
      state.payload && state.payload.range ? state.payload.range.key : state.range
    );

    const chart = new window.Chart(canvas.getContext("2d"), {
      type: "line",
      data: {
        datasets: [
          {
            data: points.map((point) => ({ x: point[0], y: point[1] })),
            borderColor: color,
            backgroundColor: hexToRgba(color, 0.14),
            borderWidth: 2,
            pointRadius: 0,
            pointHoverRadius: 3,
            pointHitRadius: 12,
            fill: true,
            tension: 0.22,
            spanGaps: true,
          },
        ],
      },
      options: {
        responsive: true,
        maintainAspectRatio: false,
        animation: false,
        parsing: false,
        normalized: true,
        interaction: { mode: "nearest", axis: "x", intersect: false },
        plugins: {
          legend: { display: false },
          tooltip: {
            displayColors: false,
            callbacks: {
              title: (items) =>
                items.length ? formatDateTime(items[0].parsed.x, true) : "",
              label: (ctx) =>
                valueFormat.format(ctx.parsed.y) + (unit ? " " + unit : ""),
            },
          },
        },
        scales: {
          x: {
            type: "linear",
            /* Default "ticks" bounds would extend the axis to the next nice
             * tick, so the series stops short of the right edge and the last
             * label reads like a future date. */
            bounds: "data",
            grid: { display: false, drawTicks: false },
            border: { display: false },
            ticks: {
              maxTicksLimit: 4,
              maxRotation: 0,
              color: "#6f8199",
              font: { size: 10 },
              callback: (value) => formatTick(value),
            },
          },
          y: {
            position: "right",
            grid: { color: "rgba(34, 48, 65, 0.65)", drawTicks: false },
            border: { display: false },
            ticks: {
              maxTicksLimit: 4,
              color: "#6f8199",
              font: { size: 10 },
              callback: (value) => axisTick(value),
            },
          },
        },
      },
    });
    state.charts.push(chart);
  }

  // ------------------------------------------------------------------ boot

  function init() {
    readInitialState();
    renderRanges(FALLBACK_RANGES);

    els.refresh.addEventListener("click", () => fetchDashboard(true));

    els.ranges.addEventListener("click", (event) => {
      const button = event.target.closest("button[data-range]");
      if (!button || button.dataset.range === state.range) return;
      state.range = button.dataset.range;
      renderRanges(
        state.payload ? state.payload.available_ranges : FALLBACK_RANGES
      );
      syncUrl();
      fetchDashboard(false);
    });

    els.tabs.addEventListener("click", (event) => {
      const button = event.target.closest("button[data-tab]");
      if (button) selectTab(button.dataset.tab);
    });
    els.tabs.addEventListener("keydown", onTabKeydown);

    document.addEventListener("visibilitychange", () => {
      if (
        document.visibilityState === "visible" &&
        Date.now() - state.lastLoadedAt > REFRESH_MS
      ) {
        fetchDashboard(false);
      }
    });

    state.timer = window.setInterval(() => {
      if (document.visibilityState === "visible") fetchDashboard(false);
    }, REFRESH_MS);

    fetchDashboard(false);
  }

  init();
})();

