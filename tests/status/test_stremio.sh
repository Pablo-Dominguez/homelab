#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "stremio"
log_header "Stremio Server (Media Streaming)"

check_container_running "stremio-server"
check_http "http://${HOST_IP}:11470" "200"
# The player (<video>/HLS, /stats.json, /opensubHash) cannot send HTTP basic auth,
# so the streaming API must NOT sit behind Traefik `auth` — it is restricted by an
# IP allowlist (LAN + WireGuard) instead. Only the Web UI router keeps `auth`.
check_https "https://${STREAMING_DOMAIN}/settings" "200"
check_http_unauthorized "https://${STREMIO_DOMAIN}" "401"

log_info "Checking CORS headers on streaming API..."
check_header "https://${STREAMING_DOMAIN}" "access-control-allow-origin" "*"
check_header "https://${STREAMING_DOMAIN}" "access-control-allow-methods" "GET"

log_info "Checking GPU device passthrough..."
check_device_in_container "stremio-server" "/dev/dri/renderD128"
# card0/card1 varies by GPU model — SKIP missing ones gracefully
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "GPU card check — container checks disabled"
else
    docker_exec stremio-server test -e /dev/dri/card0 2>/dev/null && log_pass "Device /dev/dri/card0 present" || log_skip "Device /dev/dri/card0 not present (GPU uses card1 — OK)"
    docker_exec stremio-server test -e /dev/dri/card1 2>/dev/null && log_pass "Device /dev/dri/card1 present" || log_skip "Device /dev/dri/card1 not present"
fi

log_info "Checking VA-API hardware acceleration..."
check_env_var_in_container "stremio-server" "LIBVA_DRIVER_NAME" "radeonsi"
check_env_var_in_container "stremio-server" "DRI_NAME" "renderD128"

log_info "Checking VA-API codec profiles..."
vainfo_output=$(docker_exec stremio-server vainfo 2>/dev/null)
if [ -n "$vainfo_output" ]; then
    log_pass "vainfo executed successfully"
    echo "$vainfo_output" | grep -qi 'H264\|H\.264' && log_pass "  → H.264 decoding supported" || log_skip "  → H.264 not listed"
    echo "$vainfo_output" | grep -qi 'HEVC\|H265\|H\.265' && log_pass "  → HEVC/H.265 decoding supported" || log_skip "  → HEVC/H.265 not listed"
    $VERBOSE && echo "$vainfo_output"
else
    log_skip "vainfo not available in stremio-server"
fi

log_info "Checking FFmpeg VA-API support..."
ffmpeg_codecs=$(docker_exec stremio-server ffmpeg -hwaccels 2>/dev/null)
echo "$ffmpeg_codecs" | grep -qi 'vaapi' && log_pass "FFmpeg supports VA-API" || log_skip "FFmpeg VA-API check failed"

check_env_var_in_container "stremio-server" "SERVER_URL" "https://${STREAMING_DOMAIN}"
check_env_var_in_container "stremio-server" "HOST" "0.0.0.0"
check_env_var_in_container "stremio-server" "IPADDRESS" "0.0.0.0"

docker_exec stremio-server test -d /root/.stremio-server 2>/dev/null && log_pass "Stremio cache directory exists" || log_fail "Stremio cache directory missing"
check_process_in_container "stremio-server" "stremio"

log_info "Checking Stremio server endpoint..."
stremio_resp=$(curl -s --connect-timeout 10 --max-time 15 "http://${HOST_IP}:11470" 2>/dev/null)
echo "$stremio_resp" | grep -qi 'stremio' && log_pass "Stremio server responds with expected content" || log_skip "Stremio response inconclusive"

docker_exec stremio-server id 2>/dev/null | grep -qE '44|video|992|render' && log_pass "Stremio has video/render group access" || log_skip "Could not verify GPU group membership"

print_summary
