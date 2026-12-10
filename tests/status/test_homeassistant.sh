#!/bin/bash
# ============================================================
# homeassistant — Home Assistant home automation hub
# ============================================================
# Single container, routed at <HOMEASSISTANT_DOMAIN> (default
# homeassistant.<STREAMING_DOMAIN>). Two things this test exists to keep true:
#   1. the router carries NO basic `auth` — the companion apps and any
#      long-lived-token client cannot answer the challenge, and a browser would
#      happily work while the app fails to log in (same rule as Nextcloud,
#      Komga and Stremio's API router), and
#   2. the state directory is outside the repo: the image runs as root, so a
#      config bind mount inside the checkout would be root-owned and
#      un-committable — the failure that hit AdGuard's config file.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "homeassistant"
log_header "Home Assistant (Home Automation)"

HA_URL="https://${HOMEASSISTANT_DOMAIN}"
HA_CONFIG_DIR="${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}"

log_info "--- Container ---"
check_container_running "homeassistant"
check_container_healthy "homeassistant"
check_no_published_ports "homeassistant"
check_routed_through_traefik "homeassistant"
check_env_var_in_container "homeassistant" "TZ" "${TZ:-Europe/Madrid}"

log_info ""
log_info "--- Container hardening ---"
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Hardening flags — Docker checks disabled"
else
    inspect_ha() { docker_cmd inspect -f "$1" "homeassistant" 2>/dev/null; }

    if inspect_ha '{{json .HostConfig.CapDrop}}' | grep -q 'ALL'; then
        log_pass "All capabilities dropped (cap_drop: ALL)"
    else
        log_fail "cap_drop does not contain ALL"
    fi

    # NET_RAW is the one capability granted on purpose: the ping/network
    # integrations open raw ICMP sockets and fail with EPERM without it.
    if inspect_ha '{{json .HostConfig.CapAdd}}' | grep -q 'NET_RAW'; then
        log_pass "NET_RAW added (ping/network integrations need raw ICMP)"
    else
        log_fail "cap_add does not contain NET_RAW — ICMP-based integrations will fail"
    fi

    if inspect_ha '{{json .HostConfig.SecurityOpt}}' | grep -q 'no-new-privileges'; then
        log_pass "no-new-privileges is set"
    else
        log_fail "no-new-privileges is missing"
    fi

    # Upstream's compose example is privileged + network_mode: host; that is
    # explicitly not what this deployment does.
    if [ "$(inspect_ha '{{.HostConfig.Privileged}}')" = "false" ]; then
        log_pass "Not privileged, not network_mode: host"
    else
        log_fail "Container is privileged — only NET_RAW is meant to be granted"
    fi

    mem_limit="$(inspect_ha '{{.HostConfig.Memory}}')"
    if [ "$mem_limit" = "1073741824" ]; then
        log_pass "Memory limit is 1G"
    else
        log_fail "Memory limit is '${mem_limit:-unknown}' (expected 1G = 1073741824)"
    fi

    # `init: true` must stay OFF: the image is s6-overlay based and its PID-1
    # shim aborts with "s6-overlay-suexec: fatal: can only run as pid 1" (exit
    # 100, endless restarts) as soon as anything else is PID 1. s6 already
    # supervises the processes it starts, so docker-init is not needed — this
    # assertion exists to stop `init:` from being "fixed" back in.
    if [ "$(inspect_ha '{{.HostConfig.Init}}')" = "true" ]; then
        log_fail "init: true is set — s6-overlay refuses to run as non-PID-1, the container will crash-loop (exit 100)"
    else
        log_pass "No docker-init (the image's s6-overlay must own PID 1)"
    fi
    ha_pid1="$(inspect_ha '{{.Path}}')"
    case "$ha_pid1" in
        */init*|*/s6-*) log_pass "PID 1 is the image's own s6 init ('$ha_pid1')" ;;
        "") log_skip "PID 1 entrypoint — unable to read it" ;;
        *) log_fail "PID 1 is '$ha_pid1', not the image's s6 init — s6-overlay cannot start" ;;
    esac

    # Pinned, not a documented requirement: the image is root by default and
    # that is accepted (cap_drop ALL + no-new-privileges instead), but the test
    # pins it so a silent switch to `user:` cannot break /config writes.
    ha_uid="$(docker_exec "homeassistant" id -u 2>/dev/null)"
    if [ -z "$ha_uid" ]; then
        log_skip "Container user — unable to read it"
    elif [ "$ha_uid" = "0" ]; then
        log_pass "Runs as root (image default; contained by cap_drop ALL + no-new-privileges)"
    else
        log_fail "Runs as uid $ha_uid, not the image default root — /config writes may fail"
    fi
fi

log_info ""
log_info "--- Functional Checks (in-container, no curl/wget needed) ---"
# python3 is the application itself, so it is the one interpreter guaranteed to
# exist; the probes use urllib. /manifest.json is served by the frontend, and
# /api/ answers 401 from HA's own auth (the router in front has no basic auth).
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "In-container probes — container checks disabled (remote mode)"
else
    probe_manifest="$(docker_exec "homeassistant" python3 -c "
import json
import urllib.request

data = json.load(urllib.request.urlopen('http://127.0.0.1:8123/manifest.json', timeout=10))
assert data['name'] == 'Home Assistant', data.get('name')
print('manifest ok:', data['name'])
" 2>/dev/null)"
    case "$probe_manifest" in
        "manifest ok: Home Assistant")
            log_pass "/manifest.json served and identifies as Home Assistant" ;;
        *)
            log_fail "/manifest.json probe failed (got '${probe_manifest:-no output}')" ;;
    esac

    probe_api="$(docker_exec "homeassistant" python3 -c "
import urllib.error
import urllib.request

try:
    urllib.request.urlopen('http://127.0.0.1:8123/api/', timeout=10)
except urllib.error.HTTPError as exc:
    print('api status', exc.code)
else:
    raise SystemExit('unauthenticated /api/ was served')
" 2>/dev/null)"
    if [ "$probe_api" = "api status 401" ]; then
        log_pass "/api/ requires HA's own auth (401 without a token)"
    else
        log_fail "/api/ auth probe failed (got '${probe_api:-no output}', expected 401)"
    fi

    check_process_in_container "homeassistant" "hass"

    # HA 2026.x keeps its HTTP config in .storage/http: the YAML `http:` block is
    # imported once and ignored afterwards, and a staged config is only a trial.
    # Every request carrying Traefik's X-Forwarded-For is answered 400 unless the
    # *stable* slot trusts the proxy, so assert the effective value. The store is
    # 0600 root and unreadable as the invoking user, hence the in-container read.
    ha_http_conf="$(docker_exec "homeassistant" python3 -c "
import json

with open('/config/.storage/http', encoding='utf-8') as handle:
    stable = json.load(handle)['data'].get('stable') or {}
trusted = stable.get('trusted_proxies') or []
if stable.get('use_x_forwarded_for') is True and '172.16.0.0/12' in trusted:
    print('ok')
else:
    print('use_x_forwarded_for=%r trusted_proxies=%r' % (stable.get('use_x_forwarded_for'), trusted))
" 2>/dev/null)"
    if [ -z "$ha_http_conf" ]; then
        log_skip "X-Forwarded-For config — .storage/http unreadable (HA still starting?)"
    elif [ "$ha_http_conf" = "ok" ]; then
        log_pass "HTTP config trusts Traefik's X-Forwarded-For (stable slot, not a trial)"
    else
        log_fail "HTTP config does not trust Traefik's X-Forwarded-For ($ha_http_conf) — every proxied request is answered 400; rerun ./scripts/start-homelab.sh"
    fi
fi

log_info ""
log_info "--- Access Control (Traefik, pinned to $HOST_IP) ---"
# A LAN browser reaches the router by rewriting *.<STREAMING_DOMAIN> to this
# host in AdGuard. Probing through public DNS instead would hairpin and hit the
# allowlist, which answers 403 — correct, but indistinguishable from a broken
# router — so every check below pins the name with --resolve.
check_router "$HOMEASSISTANT_DOMAIN" "200"
check_router "$HOMEASSISTANT_DOMAIN" "200" "/manifest.json"
# 401 here is HA's own auth, not a middleware: it proves the request reached the
# application. A 403 would mean the ipallowlist rejected a LAN client.
check_router "$HOMEASSISTANT_DOMAIN" "401" "/api/"

# The 401 on /api/ must be HA's own auth, not a Traefik `auth` middleware: the
# companion apps cannot answer an HTTP basic-auth challenge, so an `auth`
# middleware makes the app fail to log in while a browser still works. The two
# cases are distinguishable by the challenge header, and a status other than 401
# means the request never reached HA (a 404 is the default `traefik` cert/404
# page — i.e. this router is not deployed yet).
# GET with the headers dumped, not `curl -I`: HA's /api/ view does not implement
# HEAD and answers 405, which would read as "not reaching HA" while GET is fine.
ha_api_headers="$(curl -s -k -D - -o /dev/null --connect-timeout 10 --max-time 20 \
    --resolve "${HOMEASSISTANT_DOMAIN}:443:${HOST_IP}" \
    "${HA_URL}/api/" 2>/dev/null)"
ha_api_status="$(printf '%s\n' "$ha_api_headers" | head -1 | awk '{print $2}')"
if [ -z "$ha_api_status" ]; then
    log_skip "No HTTP basic-auth challenge — nothing answered at ${HA_URL}/api/ (cannot verify)"
elif [ "$ha_api_status" = "400" ]; then
    log_fail "${HA_URL}/api/ → 400 — Home Assistant rejected the proxy headers; its HTTP config does not trust X-Forwarded-For (rerun ./scripts/start-homelab.sh)"
elif [ "$ha_api_status" != "401" ]; then
    log_fail "${HA_URL}/api/ → $ha_api_status, not 401 — the request is not reaching Home Assistant's own login"
elif printf '%s\n' "$ha_api_headers" | grep -qi '^www-authenticate:'; then
    log_fail "Router answers an HTTP basic-auth challenge — the Home Assistant companion apps cannot log in through it"
else
    log_pass "No HTTP basic-auth challenge (companion apps / long-lived tokens work)"
fi

check_header "$HA_URL" "strict-transport-security" "max-age=31536000"
check_header "$HA_URL" "x-content-type-options" "nosniff"

# The frontend opens /api/websocket right after loading; if that upgrade is
# refused (a basic-auth middleware, or the shared 20/s ratelimit bucket after a
# cold load) the UI shows "Unable to connect" while plain HTTP still answers.
# -k on purpose: the certificate is check_router's and check_tls_cert's job, and
# a freshly created router may still be waiting for its ACME cert here.
# --http1.1 is mandatory, not cosmetic: curl would otherwise negotiate h2 with
# Traefik, and a WebSocket upgrade over HTTP/2 (RFC 8441 Extended CONNECT) is
# not supported end to end — the probe then reads 400 and looks like a broken
# router while browsers (which open the socket over http/1.1) work fine.
ws_status="$(curl -s -o /dev/null -w '%{http_code}' -k --http1.1 --connect-timeout 10 --max-time 8 \
    --resolve "${HOMEASSISTANT_DOMAIN}:443:${HOST_IP}" \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
    -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
    "${HA_URL}/api/websocket" 2>/dev/null)"
if [ "$ws_status" = "101" ]; then
    log_pass "WebSocket upgrade on /api/websocket → 101 (frontend can connect)"
elif [ "$ws_status" = "404" ]; then
    log_fail "WebSocket upgrade on /api/websocket → 404 — no Home Assistant router behind ${HOMEASSISTANT_DOMAIN}"
else
    log_fail "WebSocket upgrade on /api/websocket → ${ws_status:-no response} (expected 101)"
fi

log_info ""
log_info "--- State (outside the repo, on the data drive) ---"
case "$HA_CONFIG_DIR" in
    "$REPO_ROOT"|"$REPO_ROOT"/*)
        log_fail "HOMEASSISTANT_CONFIG_DIR=$HA_CONFIG_DIR is inside the repo — root-written state there is un-committable" ;;
    *)
        log_pass "Home Assistant state lives outside the repo: $HA_CONFIG_DIR" ;;
esac
check_dir_exists "$HA_CONFIG_DIR"
# The container runs as root but with cap_drop: ALL (NET_RAW only), i.e. without
# CAP_DAC_OVERRIDE: it can only write where the owner bits allow it. A state
# directory owned by anyone but root makes HA die with
#   PermissionError: [Errno 13] Permission denied: '/config/.ha_run.lock'
# and restart-loop, so the owner is asserted rather than assumed.
if [ "$SKIP_FILE_CHECKS" = "1" ]; then
    log_skip "State directory owner — file checks disabled (remote mode)"
else
    ha_dir_owner="$(stat -c %u -- "$HA_CONFIG_DIR" 2>/dev/null)"
    if [ -z "$ha_dir_owner" ]; then
        log_fail "Cannot stat $HA_CONFIG_DIR — the state directory is not readable"
    elif [ "$ha_dir_owner" = "0" ]; then
        log_pass "State directory is root-owned (cap_drop: ALL leaves no CAP_DAC_OVERRIDE)"
    else
        log_fail "State directory is owned by uid $ha_dir_owner, not root — HA exits with 'PermissionError: /config/.ha_run.lock' and restart-loops (sudo chown 0:0 '$HA_CONFIG_DIR')"
    fi
fi
# HA writes configuration.yaml itself on the first boot (ensure_config_file), so
# its absence with a healthy container means the running HA is writing to some
# other directory than this bind mount. A deliberately unreadable state
# directory (root:root 0700) is legitimate, so fall back to the container's view
# of the same mount before failing.
if [ "$SKIP_FILE_CHECKS" = "1" ]; then
    log_skip "configuration.yaml — file checks disabled (remote mode)"
elif [ -f "$HA_CONFIG_DIR/configuration.yaml" ]; then
    log_pass "Home Assistant is writing to the bind mount (configuration.yaml present)"
elif docker_exec "homeassistant" sh -c 'test -f /config/configuration.yaml' >/dev/null 2>&1; then
    log_pass "Home Assistant is writing to the bind mount (configuration.yaml present in-container)"
else
    log_fail "No configuration.yaml in $HA_CONFIG_DIR — HA is writing elsewhere (or has never started)"
fi

log_info ""
log_info "--- Repo wiring ---"
check_file_exists "$REPO_ROOT/docker-compose.homeassistant.yml"

check_tls_cert "$HOMEASSISTANT_DOMAIN" 443

log_info ""
log_info "NOTE: the 403 (WAN-sourced) case cannot be produced from the LAN —"
log_info "access ${HA_URL} from mobile data without the VPN to see it."
log_info "NOTE: sec-headers blocks browser geolocation and microphone, so Assist"
log_info "voice input and iframe-embedded dashboards do not work from a browser."
log_info "NOTE: http: use_x_forwarded_for/trusted_proxies lives in /config/.storage/http"
log_info "(the YAML http: block is imported once and then ignored); ./scripts/start-homelab.sh"
log_info "writes the stable slot - without it every proxied request is answered 400."

print_summary
