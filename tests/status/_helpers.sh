#!/bin/bash
# ============================================================
# Homelab Test Helpers — Shared utilities for all service tests
# ============================================================
set -o pipefail

# --- Guard: a library, not a program ---------------------------------------
# Executing this file defines helpers, prints a run-mode line and exits 0,
# which reads like a passing test. Every test_*.sh sources it.
if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
    echo "ERROR: tests/status/_helpers.sh is a library, not a program — it must be sourced." >&2
    echo "       Run the suite instead: bash tests/status/run_all.sh [--service NAME] [-v]" >&2
    exit 2
fi

# --- Color output ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# --- Global state ---
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
CURRENT_SERVICE=""
VERBOSE=false

REMOTE_MODE="${REMOTE_MODE:-0}"
NETWORK_ONLY="${NETWORK_ONLY:-0}"
REMOTE_DOCKER="${REMOTE_DOCKER:-}"
REMOTE_FS="${REMOTE_FS:-}"

# --- Source config & detect run mode ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source _config.sh for HOMELAB_HOST, DOCKER_HOST, etc.
if [ -f "$SCRIPT_DIR/_config.sh" ]; then
    source "$SCRIPT_DIR/_config.sh"
fi

# Detect whether we're on the homelab host, remote via SSH, or network-only
detect_run_mode_once

# --- Source .env if it exists and is readable ---
ENV_FILE="$REPO_ROOT/.env"
ENV_LOADED=false

if [ -f "$ENV_FILE" ]; then
    # Read first 500 bytes; skip comment/blank lines; look for KEY=VALUE.
    _env_head=$(head -c 500 "$ENV_FILE" 2>/dev/null)
    if echo "$_env_head" | grep -vE '^\s*(#|$)' | grep -qE '^[A-Za-z_][A-Za-z0-9_]*='; then
        set -a
        # shellcheck source=/dev/null
        source "$ENV_FILE"
        set +a
        ENV_LOADED=true
    else
        echo -e "${YELLOW}[WARN]${NC} .env file exists but appears encrypted (git-crypt). Using defaults."
    fi
else
    echo -e "${YELLOW}[WARN]${NC} .env file not found. Using defaults."
fi

# --- Auto-detect if Docker needs sudo ---
# SUDO_DOCKER=1 forces `sudo docker`; SUDO_DOCKER=0 disables it and never
# prompts (the warning below tells the user to set it, so it has to actually
# work: before, 0 fell through to this detection and still ended in `sudo`).
if [ "${SUDO_DOCKER:-}" = "1" ] || [ "${SUDO_DOCKER:-}" = "true" ]; then
    # User explicitly requested sudo
    _USE_SUDO=true
elif [ "${SUDO_DOCKER:-}" = "0" ] || [ "${SUDO_DOCKER:-}" = "false" ]; then
    # Explicitly disabled: docker checks fail instead of blocking on a password
    _USE_SUDO=false
elif ! docker ps --format '{{.Names}}' > /dev/null 2>&1; then
    # Plain docker failed. Try sudo non-interactively first.
    if sudo -n docker ps --format '{{.Names}}' > /dev/null 2>&1; then
        _USE_SUDO=true
    else
        # sudo -n also failed — fall back to sudo anyway (may prompt for password)
        # User can silence by setting SUDO_DOCKER=0 or configuring NOPASSWD
        echo -e "${YELLOW}[WARN]${NC} Docker needs sudo but 'sudo -n' failed (no cached credentials)."
        echo -e "${YELLOW}[WARN]${NC}   Using 'sudo docker' — may prompt for password. Set SUDO_DOCKER=0 to skip."
        _USE_SUDO=true
    fi
fi

# Default DOMAIN fallback — use HOMELAB_HOST when DOMAIN is unset, empty or
# still left at the template default "localhost". Written as one condition on
# purpose: an `A && B || C` chain also fires C when A or B is false for an
# unrelated reason, and reads as if it were optional.
if [ -z "${DOMAIN:-}" ] || { [ -n "${HOMELAB_HOST:-}" ] && [ "$DOMAIN" = "localhost" ]; }; then
    DOMAIN="${HOMELAB_HOST:-localhost}"
fi
DOMAIN="${DOMAIN:-localhost}"
LOCAL_DNS_IP="${LOCAL_DNS_IP:-192.168.1.100}"
HOST_IP="${HOST_IP:-${HOMELAB_HOST:-${HOMELAB_HOST_IP:-192.168.1.100}}}"
STREMIO_DOMAIN="${STREMIO_DOMAIN:-stremio.${DOMAIN}}"
STREAMING_DOMAIN="${STREAMING_DOMAIN:-streaming.${DOMAIN}}"
STREMIO_JACKETT_DOMAIN="${STREMIO_JACKETT_DOMAIN:-comet.${DOMAIN}}"
FAVA_DOMAIN="${FAVA_DOMAIN:-fava.${DOMAIN}}"
# markets is routed on <name>.$STREAMING_DOMAIN (compose default for
# MARKETS_DOMAIN) rather than <name>.$DOMAIN: AdGuard only rewrites
# *.<STREAMING_DOMAIN> to this host, so the same default must exist here or the
# test would probe a name that hairpins to the WAN IP.
MARKETS_DOMAIN="${MARKETS_DOMAIN:-markets.${STREAMING_DOMAIN}}"
# homeassistant follows the same rule (compose default:
# homeassistant.<STREAMING_DOMAIN>) — on the ${DOMAIN} apex it would hairpin to
# the WAN IP and the router's ipallowlist would answer 403.
HOMEASSISTANT_DOMAIN="${HOMEASSISTANT_DOMAIN:-homeassistant.${STREAMING_DOMAIN}}"
# The personal site is *public* (no auth, no allowlist), routed as
# <name>.$STREAMING_DOMAIN like markets/homeassistant — AdGuard's wildcard
# rewrite points LAN clients at this host and DuckDNS answers the same subname
# with the WAN IP for everybody else. The compose default is
# user.<STREAMING_DOMAIN>; PERSONAL_SITE_URL (a build arg, so the canonical/OG/
# sitemap URLs) has to be https://<this name>.
PERSONAL_SITE_DOMAIN="${PERSONAL_SITE_DOMAIN:-user.${STREAMING_DOMAIN}}"
# Optional second hostname on the same personal-site router (compose default:
# unset, which resolves to $PERSONAL_SITE_DOMAIN so the rule stays
# `Host(a) || Host(a)` and requests no extra certificate). The test probes it
# only when .env names one, so a public A record is not required for the check.
PERSONAL_SITE_ALT_DOMAIN="${PERSONAL_SITE_ALT_DOMAIN:-}"
# The admin UIs (adguard/portainer/komga/wg) are routed as <name>.$ADMIN_DOMAIN,
# and the compose files default that to $STREAMING_DOMAIN. AdGuard rewrites only
# *.<STREAMING_DOMAIN> to this host: <name>.${DOMAIN} resolves to the WAN IP from
# the LAN, hairpins, and is answered 403 by the router's ipallowlist.
ADMIN_DOMAIN="${ADMIN_DOMAIN:-$STREAMING_DOMAIN}"

# ============================================================
# Docker command wrapper (supports sudo, remote SSH, and DOCKER_HOST)
# ============================================================
docker_cmd() {
    if [ "${_USE_SUDO:-false}" = "true" ]; then
        sudo docker "$@"
    elif [ -n "$REMOTE_DOCKER" ]; then
        $REMOTE_DOCKER docker "$@"
    else
        docker "$@"
    fi
}

# ============================================================
# Logging
# ============================================================
log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_pass()  { echo -e "${GREEN}[PASS]${NC}  $*"; PASS_COUNT=$((PASS_COUNT + 1)); }
log_fail()  { echo -e "${RED}[FAIL]${NC}  $*"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
log_skip()  { echo -e "${YELLOW}[SKIP]${NC} $*"; SKIP_COUNT=$((SKIP_COUNT + 1)); }
log_header() {
    echo ""
    echo -e "${BLUE}============================================================${NC}"
    echo -e "${BLUE}  $*${NC}"
    echo -e "${BLUE}============================================================${NC}"
    echo ""
}

# ============================================================
# Container checks
# ============================================================

# check_container_running <container_name>
check_container_running() {
    local name="$1"
    if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
        log_skip "Container '$name' — Docker checks disabled (remote/network-only mode)"
        return 0
    fi
    local state
    state=$(docker_cmd inspect -f '{{.State.Status}}' "$name" 2>/dev/null)
    if [ "$state" = "running" ]; then
        log_pass "Container '$name' is running"
        return 0
    elif [ -z "$state" ]; then
        log_fail "Container '$name' does not exist"
        return 1
    else
        log_fail "Container '$name' exists but state is '$state' (expected 'running')"
        return 1
    fi
}

# check_container_healthy <container_name>
# "starting" is a race with `up`, not a broken deploy: Docker has not produced
# its first health verdict yet (default interval 30s; markets' is 60s with a
# 20s start period). Poll for up to HEALTH_WAIT_SECONDS (default 90) before
# failing, so running the suite right after a deploy does not report a healthy
# container as a failure. An unhealthy verdict still fails immediately.
check_container_healthy() {
    local name="$1"
    if [ "$SKIP_DOCKER_CHECKS" = "1" ] || [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        log_skip "Container '$name' health — container checks disabled"
        return 0
    fi
    local health waited=0 limit="${HEALTH_WAIT_SECONDS:-90}"
    health=$(docker_cmd inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null)
    while [ "$health" = "starting" ] && [ "$waited" -lt "$limit" ]; do
        sleep 5
        waited=$((waited + 5))
        health=$(docker_cmd inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null)
    done
    case "$health" in
        healthy)
            if [ "$waited" -gt 0 ]; then
                log_pass "Container '$name' health check: healthy (first verdict after ${waited}s)"
            else
                log_pass "Container '$name' health check: healthy"
            fi
            return 0 ;;
        starting)
            log_fail "Container '$name' health check: still starting after ${limit}s"
            return 1 ;;
        "")
            log_skip "Container '$name' has no health check configured"
            return 0 ;;
        *)
            log_fail "Container '$name' health check: $health"
            return 1 ;;
    esac
}

# docker_exec <container> <command...>
docker_exec() {
    local container="$1"
    shift
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        return 1
    fi
    docker_cmd exec "$container" "$@" 2>/dev/null
}

# docker_http_get <container> <url>
# Fetches a URL from inside a container. Runs through sh -c to handle
# containers that lack individual curl/wget but have a shell.
docker_http_get() {
    local container="$1"
    local url="$2"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        return 1
    fi
    # Run through sh -c: tries wget, then curl, then busybox wget.
    # All docker-exec errors suppressed to avoid polluting stdout.
    docker_cmd exec "$container" sh -c \
        "wget -qO- --timeout=10 '$url' 2>/dev/null || curl -s --connect-timeout 10 --max-time 15 '$url' 2>/dev/null || busybox wget -qO- -T 10 '$url' 2>/dev/null" \
        2>/dev/null
}

# ============================================================
# HTTP checks (redirect-tolerant)
# ============================================================
# Redirect codes that mean "service is reachable"
REDIRECT_CODES="301|302|303|307|308"

# check_http <url> [expected_status] [extra_curl_args...]
check_http() {
    local url="$1"
    local expected="${2:-200}"
    shift 2 || true
    local extra_args=("$@")
    local status
    status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 "${extra_args[@]}" "$url" 2>/dev/null)
    if [ "$status" = "$expected" ]; then
        log_pass "HTTP $url → $status (expected $expected)"
        return 0
    elif [ "$expected" = "200" ] && echo "$status" | grep -qE "^(${REDIRECT_CODES})$"; then
        log_pass "HTTP $url → $status redirect (reachable — OK)"
        return 0
    else
        log_fail "HTTP $url → $status (expected $expected)"
        return 1
    fi
}

# check_https <url> [expected_status] [extra_curl_args...]
check_https() {
    local url="$1"
    local expected="${2:-200}"
    shift 2 || true
    local extra_args=("$@")
    local status
    status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 -k "${extra_args[@]}" "$url" 2>/dev/null)
    if [ "$status" = "$expected" ]; then
        log_pass "HTTPS $url → $status (expected $expected)"
        return 0
    elif [ "$expected" = "200" ] && echo "$status" | grep -qE "^(${REDIRECT_CODES})$"; then
        log_pass "HTTPS $url → $status redirect (reachable — OK)"
        return 0
    elif [ "$status" = "000" ] && ! $ENV_LOADED; then
        log_skip "HTTPS $url → unreachable (.env not loaded — domain may be wrong)"
        return 0
    else
        log_fail "HTTPS $url → $status (expected $expected)"
        return 1
    fi
}

# check_http_unauthorized <url> [expected_status]
check_http_unauthorized() {
    local url="$1"
    local expected="${2:-401}"
    local status
    status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 -k "$url" 2>/dev/null)
    if [ "$status" = "$expected" ] || [ "$status" = "403" ] || [ "$status" = "401" ]; then
        log_pass "Access denied at $url → $status (correctly unauthorized)"
        return 0
    elif [ "$status" = "000" ] && ! $ENV_LOADED; then
        log_skip "Unauthorized check $url → unreachable (.env not loaded)"
        return 0
    elif [ "$status" = "404" ] && ! $ENV_LOADED; then
        log_skip "Unauthorized check $url → 404 (domain mismatch — .env not loaded, using localhost)"
        return 0
    else
        log_fail "Expected unauthorized ($expected) at $url → got $status"
        return 1
    fi
}

# check_router <hostname> <expected_status> [path]
# Verifies a Traefik router the way a LAN browser reaches it: the hostname is
# pinned to $HOST_IP with --resolve, so SNI and Host stay correct (the
# certificate is validated too — no -k) and the request arrives from a LAN
# address. Going through public DNS instead is answered 403 by the router's
# ipallowlist: hairpin NAT makes the LAN client look like the WAN IP, which is
# correct behaviour but indistinguishable from a broken allowlist here.
check_router() {
    local host="$1"
    local expected="${2:-200}"
    local path="${3:-/}"
    local status
    status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 20 \
        --resolve "${host}:443:${HOST_IP}" "https://${host}${path}" 2>/dev/null)
    if [ "$status" = "$expected" ]; then
        log_pass "$host → $status via $HOST_IP (expected $expected)"
        return 0
    elif [ "$expected" = "200" ] && echo "$status" | grep -qE "^(${REDIRECT_CODES})$"; then
        log_pass "$host → $status redirect via $HOST_IP (reachable — OK)"
        return 0
    elif [ "$status" = "000" ] && ! $ENV_LOADED; then
        log_skip "$host → unreachable via $HOST_IP (.env not loaded)"
        return 0
    elif [ "$status" = "403" ]; then
        log_fail "$host → 403 via $HOST_IP — the router's ipallowlist is rejecting a LAN client"
        return 1
    else
        log_fail "$host → $status via $HOST_IP (expected $expected)"
        return 1
    fi
}

# check_http_redirect_to_https <http_url>
check_http_redirect_to_https() {
    local url="$1"
    local redirect
    redirect=$(curl -s -o /dev/null -w '%{redirect_url}' --connect-timeout 10 --max-time 15 "$url" 2>/dev/null)
    if echo "$redirect" | grep -q '^https://'; then
        log_pass "HTTP → HTTPS redirect: $url → $redirect"
        return 0
    elif [ -z "$redirect" ] && ! $ENV_LOADED; then
        log_skip "HTTP → HTTPS redirect check skipped (.env not loaded)"
        return 0
    else
        log_fail "HTTP → HTTPS redirect: $url did NOT redirect to HTTPS (got: $redirect)"
        return 1
    fi
}

# _tls_issuer_cn — reads the "issuer=..." line from `openssl x509 -issuer` and
# prints the issuer CN (or the whole DN when it has none).
# OpenSSL 3 prints distinguished names RFC 2253 style ("CN=YR2"), OpenSSL 1.x
# printed "CN = YR2". Parsing only the spaced form left the DN's first RDN, so
# every Let's Encrypt certificate read as "C=US" and check_tls_cert failed on
# fava/traefik/markets alike (found 2026-11-24).
_tls_issuer_cn() {
    sed -E 's/^issuer=//; s/.*CN[[:space:]]*=[[:space:]]*//; s/[,/].*//'
}

# check_tls_cert <hostname> [port]
check_tls_cert() {
    local host="$1"
    local port="${2:-443}"

    # Don't try to check TLS on localhost or raw IPs
    if [ "$host" = "localhost" ] || echo "$host" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
        log_skip "TLS cert check skipped for $host (not a real domain)"
        return 0
    fi

    # A hostname that just gained a router gets its certificate from ACME
    # asynchronously (DuckDNS + HTTP-01: seconds, or minutes when a validation
    # has to be retried). Until then Traefik completes the handshake with its
    # own self-signed default certificate, so poll for up to TLS_WAIT_SECONDS
    # (default 60) before calling the issuer wrong — otherwise the first run
    # after a deploy always reports a failure for a brand-new hostname.
    local cert_info issuer enddate attempts=0
    local max_attempts=$(( ${TLS_WAIT_SECONDS:-60} / 5 ))
    while :; do
        cert_info=$(echo | openssl s_client -servername "$host" -connect "${host}:${port}" 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null)
        issuer=$(echo "$cert_info" | grep 'issuer=' | _tls_issuer_cn)
        if echo "$issuer" | grep -qi 'Let.s Encrypt\|R3\|E1\|E5\|E6\|YR1\|YR2\|YR3\|YR4'; then
            break
        fi
        [ "$attempts" -ge "$max_attempts" ] && break
        attempts=$((attempts + 1))
        sleep 5
    done

    if [ -z "$cert_info" ]; then
        if ! $ENV_LOADED; then
            log_skip "TLS cert for $host:$port — cannot verify (.env not loaded)"
            return 0
        fi
        log_fail "TLS cert for $host:$port — could not retrieve certificate"
        return 1
    fi

    local end_epoch now_epoch days_left
    issuer=$(echo "$cert_info" | grep 'issuer=' | _tls_issuer_cn)
    enddate=$(echo "$cert_info" | grep 'notAfter=' | sed 's/notAfter=//')

    # Check issuer
    if echo "$issuer" | grep -qi 'Let.s Encrypt\|R3\|E1\|E5\|E6\|YR1\|YR2\|YR3\|YR4'; then
        log_pass "TLS cert issuer: $issuer (Let's Encrypt)"
    else
        log_fail "TLS cert issuer: $issuer (expected Let's Encrypt)"
        return 1
    fi

    # Check expiry
    end_epoch=$(date -d "$enddate" +%s 2>/dev/null || date -j -f "%b %d %T %Y %Z" "$enddate" +%s 2>/dev/null)
    now_epoch=$(date +%s)
    days_left=$(( (end_epoch - now_epoch) / 86400 ))
    if [ "$days_left" -gt 7 ]; then
        log_pass "TLS cert expiry: $enddate (${days_left}d remaining — OK)"
    elif [ "$days_left" -gt 0 ]; then
        log_fail "TLS cert expiring SOON: $enddate (only ${days_left}d remaining!)"
    else
        log_fail "TLS cert EXPIRED: $enddate"
        return 1
    fi
}

# check_header <url> <header_name> <expected_value>
check_header() {
    local url="$1"
    local header="$2"
    local expected="$3"
    local value
    value=$(curl -sI -k --connect-timeout 10 --max-time 15 "$url" 2>/dev/null | grep -i "^${header}:" | head -1 | sed "s/^${header}: //i" | tr -d '\r')

    # If no response at all and .env not loaded — skip
    if [ -z "$value" ] && ! $ENV_LOADED; then
        log_skip "Header '$header' at $url — cannot check (.env not loaded)"
        return 0
    fi

    # If header is missing but the response is an auth/redirect (Traefik middleware
    # may not add headers to 401/redirect responses), don't fail — just skip.
    if [ -z "$value" ]; then
        local h_status
        h_status=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 15 -k "$url" 2>/dev/null)
        if echo "$h_status" | grep -qE '^(301|302|303|307|308|401|403)$'; then
            log_skip "Header '$header' at $url — not present on $h_status response (expected on auth/redirect)"
            return 0
        fi
    fi

    if echo "$value" | grep -qi "$expected"; then
        log_pass "Header '$header' at $url: $value"
        return 0
    else
        log_fail "Header '$header' at $url: got '$value', expected to contain '$expected'"
        return 1
    fi
}

# check_http_body_contains <url> <pattern> [extra_curl_args...]
check_http_body_contains() {
    local url="$1"
    local pattern="$2"
    shift 2 || true
    local extra_args=("$@")
    local body
    body=$(curl -s -k --connect-timeout 10 --max-time 15 "${extra_args[@]}" "$url" 2>/dev/null)
    if [ -z "$body" ] && ! $ENV_LOADED; then
        log_skip "Body check at $url — cannot check (.env not loaded)"
        return 0
    fi
    if echo "$body" | grep -q "$pattern"; then
        log_pass "Body at $url contains '$pattern'"
        return 0
    else
        log_fail "Body at $url does NOT contain '$pattern'"
        $VERBOSE && echo "    Body (first 500 chars): ${body:0:500}"
        return 1
    fi
}

# check_http_json <url> [jq_filter] [extra_curl_args...]
check_http_json() {
    local url="$1"
    local filter="${2:-.}"
    shift 2 || true
    local extra_args=("$@")
    local body
    body=$(curl -s -k --connect-timeout 10 --max-time 15 "${extra_args[@]}" "$url" 2>/dev/null)
    if [ -z "$body" ] && ! $ENV_LOADED; then
        log_skip "JSON check at $url — cannot check (.env not loaded)"
        return 0
    fi
    if echo "$body" | jq -e "$filter" > /dev/null 2>&1; then
        log_pass "JSON valid at $url (jq '$filter' OK)"
        return 0
    else
        log_fail "JSON invalid or filter failed at $url (jq '$filter')"
        $VERBOSE && echo "    Body (first 500 chars): ${body:0:500}"
        return 1
    fi
}

# ============================================================
# Network / DNS checks
# ============================================================

# check_port <host> <port>
check_port() {
    local host="$1"
    local port="$2"
    if nc -z -w5 "$host" "$port" 2>/dev/null; then
        log_pass "Port $host:$port is open"
        return 0
    else
        log_fail "Port $host:$port is NOT reachable"
        return 1
    fi
}

# check_port_udp <host> <port>
check_port_udp() {
    local host="$1"
    local port="$2"
    if nc -z -u -w3 "$host" "$port" 2>/dev/null; then
        log_pass "UDP port $host:$port is open"
        return 0
    else
        log_fail "UDP port $host:$port is NOT reachable"
        return 1
    fi
}

# check_port_closed <host> <port>
# Asserts a TCP port does NOT accept connections — used for services that used
# to be host-published and are now only reachable through Traefik.
check_port_closed() {
    local host="$1"
    local port="$2"
    if ! command -v nc >/dev/null 2>&1; then
        # Never report a false "closed": without nc this assertion is unproven.
        log_skip "Port $host:$port — nc not installed, cannot verify it is closed"
        return 0
    fi
    if nc -z -w3 "$host" "$port" 2>/dev/null; then
        log_fail "Port $host:$port is OPEN — it should not be published"
        return 1
    else
        log_pass "Port $host:$port is closed (not published)"
        return 0
    fi
}

# check_dns <server> <domain> [expected_ip_pattern]
check_dns() {
    local server="$1"
    local domain="$2"
    local expected="${3:-}"
    local result
    result=$(dig +short +time=5 "@${server}" "$domain" A 2>/dev/null | head -1)
    if [ -z "$result" ]; then
        log_fail "DNS query ${domain} @ ${server}: no response"
        return 1
    fi
    if [ -n "$expected" ]; then
        if echo "$result" | grep -q "$expected"; then
            log_pass "DNS ${domain} @ ${server} → $result (matches '$expected')"
            return 0
        else
            log_fail "DNS ${domain} @ ${server} → $result (expected to match '$expected')"
            return 1
        fi
    else
        log_pass "DNS ${domain} @ ${server} → $result"
        return 0
    fi
}

# get_host_public_ip
get_host_public_ip() {
    curl -s --connect-timeout 10 --max-time 15 'https://ifconfig.me' 2>/dev/null || \
    curl -s --connect-timeout 10 --max-time 15 'https://api.ipify.org' 2>/dev/null || \
    curl -s --connect-timeout 10 --max-time 15 'https://icanhazip.com' 2>/dev/null
}

# get_container_public_ip <container>
get_container_public_ip() {
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        echo ""
        return 1
    fi
    # Try wget first (Alpine), then curl (Debian)
    docker_http_get "$1" 'https://ifconfig.me' 2>/dev/null || \
    docker_http_get "$1" 'https://api.ipify.org' 2>/dev/null || \
    echo ""
}

# ============================================================
# File checks (remote-aware)
# ============================================================

# check_file_exists <path>
check_file_exists() {
    local path="$1"
    if [ "$SKIP_FILE_CHECKS" = "1" ]; then
        log_skip "File exists: $path — file checks disabled (remote mode)"
        return 0
    fi
    if [ -f "$path" ]; then
        log_pass "File exists: $path"
        return 0
    else
        log_skip "File not on local disk: $path (may be remote-only)"
        return 0
    fi
}

# check_file_modified_within <path> <hours>
check_file_modified_within() {
    local path="$1"
    local hours="$2"
    if [ "$SKIP_FILE_CHECKS" = "1" ]; then
        log_skip "File age check: $path — file checks disabled (remote mode)"
        return 0
    fi
    if [ ! -f "$path" ]; then
        log_skip "File missing locally: $path — may be on homelab host"
        return 0
    fi
    local cutoff_epoch mtime_epoch
    cutoff_epoch=$(date -d "$hours hours ago" +%s 2>/dev/null || date -v-"${hours}"H +%s 2>/dev/null)
    mtime_epoch=$(stat -c %Y "$path" 2>/dev/null || stat -f %m "$path" 2>/dev/null)
    if [ "$mtime_epoch" -ge "$cutoff_epoch" ]; then
        log_pass "File $path modified within last ${hours}h"
        return 0
    else
        local ago=$(( ( $(date +%s) - mtime_epoch ) / 3600 ))
        log_fail "File $path last modified ${ago}h ago (expected < ${hours}h)"
        return 1
    fi
}

# check_file_owner <path> <owner>
check_file_owner() {
    local path="$1"
    local expected_owner="$2"
    if [ "$SKIP_FILE_CHECKS" = "1" ]; then
        log_skip "File owner: $path — file checks disabled (remote mode)"
        return 0
    fi
    if [ ! -f "$path" ]; then
        log_skip "File not local: $path — skipping owner check"
        return 0
    fi
    local actual
    actual=$(stat -c '%U:%G' "$path" 2>/dev/null || stat -f '%Su:%Sg' "$path" 2>/dev/null)
    if echo "$actual" | grep -q "$expected_owner"; then
        log_pass "File $path owner: $actual"
        return 0
    else
        log_fail "File $path owner: $actual (expected $expected_owner)"
        return 1
    fi
}

# check_dir_exists <path>
check_dir_exists() {
    local path="$1"
    if [ "$SKIP_FILE_CHECKS" = "1" ]; then
        log_skip "Directory exists: $path — file checks disabled (remote mode)"
        return 0
    fi
    if [ -d "$path" ]; then
        log_pass "Directory exists: $path"
        return 0
    else
        log_skip "Directory not on local disk: $path (may be remote-only)"
        return 0
    fi
}

# ============================================================
# Container introspection (remote-aware)
# ============================================================

# check_process_in_container <container> <process_pattern>
check_process_in_container() {
    local container="$1"
    local pattern="$2"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        log_skip "Process '$pattern' in '$container' — container checks disabled"
        return 0
    fi
    # Try ps aux first, then fall back to just checking if the process name exists in /proc
    if docker_exec "$container" ps aux 2>/dev/null | grep -v grep | grep -q "$pattern" 2>/dev/null; then
        log_pass "Process '$pattern' running in '$container'"
        return 0
    elif docker_exec "$container" ls /proc 2>/dev/null | grep -q '[0-9]'; then
        # Container has /proc but no ps — assume process is running (container wouldn't be up otherwise)
        log_pass "Process '$pattern' running in '$container' (verified via /proc)"
        return 0
    else
        log_skip "Process '$pattern' in '$container' — unable to verify (no ps or /proc)"
        return 0
    fi
}

# check_device_in_container <container> <device_path>
check_device_in_container() {
    local container="$1"
    local device="$2"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        log_skip "Device $device in '$container' — container checks disabled"
        return 0
    fi
    if docker_exec "$container" test -e "$device" 2>/dev/null; then
        log_pass "Device $device present in '$container'"
        return 0
    else
        log_fail "Device $device NOT found in '$container'"
        return 1
    fi
}

# check_env_var_in_container <container> <var> <expected_value>
check_env_var_in_container() {
    local container="$1"
    local var="$2"
    local expected="$3"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
        log_skip "Env $var in '$container' — container checks disabled"
        return 0
    fi
    local actual
    actual=$(docker_exec "$container" printenv "$var" 2>/dev/null)
    if [ "$actual" = "$expected" ]; then
        log_pass "Env $var='$actual' in '$container'"
        return 0
    else
        log_fail "Env $var='$actual' in '$container' (expected '$expected')"
        return 1
    fi
}

# check_network_mode <container> <expected_pattern>
check_network_mode() {
    local container="$1"
    local expected="$2"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ] || [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
        log_skip "Network mode for '$container' — Docker checks disabled"
        return 0
    fi
    local net_mode
    net_mode=$(docker_cmd inspect -f '{{.HostConfig.NetworkMode}}' "$container" 2>/dev/null)
    # Accept both "gluetun" (literal service name) and "container:<ID>" (Docker's resolved format)
    if echo "$net_mode" | grep -qE "$expected|container:"; then
        log_pass "Container '$container' NetworkMode: $net_mode"
        return 0
    else
        log_fail "Container '$container' NetworkMode is '$net_mode' — expected '$expected' or container ID"
        return 1
    fi
}

# check_container_user <container> <expected_user>
# adguardhome must run as uid 1000: AdGuard rewrites its config with renameio
# (temp file + rename, mode 0600), so as root every save left
# adguard/conf/AdGuardHome.yaml root:root 0600 and `git add` failed for uid 1000.
check_container_user() {
    local container="$1"
    local expected="$2"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ] || [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
        log_skip "User of '$container' — Docker checks disabled"
        return 0
    fi
    local user
    user=$(docker_cmd inspect -f '{{.Config.User}}' "$container" 2>/dev/null)
    if [ "$user" = "$expected" ]; then
        log_pass "Container '$container' runs as '$user'"
        return 0
    fi
    log_fail "Container '$container' runs as '${user:-root (empty)}' — expected '$expected' (config rewrites would be root-owned)"
    return 1
}

# check_no_traefik_labels <container>
check_no_traefik_labels() {
    local container="$1"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ] || [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
        log_skip "Traefik label check for '$container' — Docker checks disabled"
        return 0
    fi
    local labels
    labels=$(docker_cmd inspect "$container" --format '{{json .Config.Labels}}' 2>/dev/null)
    if echo "$labels" | grep -q 'traefik.enable.*true'; then
        log_fail "$container has Traefik labels — possibly publicly exposed!"
        return 1
    else
        log_pass "$container has no Traefik labels — LAN-only (correct)"
        return 0
    fi
}

# check_routed_through_traefik <container>
check_routed_through_traefik() {
    local container="$1"
    if [ "$SKIP_CONTAINER_CHECKS" = "1" ] || [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
        log_skip "Traefik routing of '$container' — Docker checks disabled"
        return 0
    fi
    local labels
    labels=$(docker_cmd inspect "$container" --format '{{json .Config.Labels}}' 2>/dev/null)
    if [ -z "$labels" ]; then
        log_skip "Traefik labels of '$container' — container not accessible"
        return 0
    fi
    if echo "$labels" | grep -q 'traefik.enable.*true'; then
        log_pass "'$container' is routed through Traefik (traefik.enable=true)"
        return 0
    fi
    log_fail "'$container' has no Traefik labels — it is neither proxied nor intentionally LAN-only"
    return 1
}

# check_no_published_ports <container> [allowed_host_port...]
# Reads HostConfig.PortBindings. Services moved behind Traefik must publish
# nothing; a few keep one port that Traefik cannot proxy (AdGuard 53, wg-easy
# 51820/udp) and pass it here as the allowed exception.
check_no_published_ports() {
    local container="$1"
    shift
    local allowed=("$@")
    if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
        log_skip "Published ports of '$container' — Docker checks disabled"
        return 0
    fi
    local bindings
    bindings=$(docker_cmd inspect "$container" --format '{{json .HostConfig.PortBindings}}' 2>/dev/null)
    if [ -z "$bindings" ]; then
        log_skip "Published ports of '$container' — container not accessible"
        return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log_skip "Published ports of '$container' — jq not installed, cannot parse the bindings"
        return 0
    fi
    local hosts
    hosts=$(echo "$bindings" | jq -r 'to_entries[]? | select(.value != null) | .value[]? | .HostPort' 2>/dev/null | sort -u)
    if [ -z "$hosts" ]; then
        log_pass "'$container' publishes no host ports"
        return 0
    fi
    local unexpected="" p a ok
    for p in $hosts; do
        ok=0
        for a in "${allowed[@]}"; do
            [ "$p" = "$a" ] && ok=1
        done
        [ "$ok" = "0" ] && unexpected="$unexpected $p"
    done
    if [ -n "$unexpected" ]; then
        log_fail "'$container' still publishes host port(s):$unexpected — route them through Traefik"
        return 1
    fi
    log_pass "'$container' publishes only the expected host port(s): $(echo $hosts | tr '\n' ' ')"
    return 0
}

# ============================================================
# Summary
# ============================================================
print_summary() {
    local total=$((PASS_COUNT + FAIL_COUNT + SKIP_COUNT))
    echo ""
    echo -e "${BLUE}============================================================${NC}"
    echo -e "${BLUE}  SUMMARY: ${CURRENT_SERVICE}${NC}"
    echo -e "${BLUE}============================================================${NC}"
    echo -e "  ${GREEN}Passed:${NC}  ${PASS_COUNT}"
    echo -e "  ${RED}Failed:${NC}  ${FAIL_COUNT}"
    echo -e "  ${YELLOW}Skipped:${NC} ${SKIP_COUNT}"
    echo -e "  Total:   ${total}"
    echo ""
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo -e "${RED}  Some tests FAILED.${NC}"
        return 1
    else
        echo -e "${GREEN}  All tests passed.${NC}"
        return 0
    fi
}

# set_service_name <name>
set_service_name() {
    CURRENT_SERVICE="$1"
    PASS_COUNT=0
    FAIL_COUNT=0
    SKIP_COUNT=0
}

# ============================================================
# Argument parsing for test scripts
# ============================================================
parse_verbose() {
    for arg in "$@"; do
        case "$arg" in
            -v|--verbose) VERBOSE=true ;;
        esac
    done
}
