#!/bin/bash
# Script to start the full homelab setup
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib/compose.sh
source "$REPO_ROOT/scripts/lib/compose.sh"

# 0. Options
PULL_IMAGES=1   # fetch newer images from registries before starting
PRUNE_IMAGES=1  # remove dangling images left behind afterwards
for arg in "$@"; do
  case "$arg" in
    --no-pull)  PULL_IMAGES=0 ;;
    --no-prune) PRUNE_IMAGES=0 ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/start-homelab.sh [--no-pull] [--no-prune]

  --no-pull   Skip pulling images from registries (use images on disk only).
  --no-prune  Skip pruning dangling images after the stack starts.

Preflight checks verify required secrets/state files exist with private
permissions, the data drive is mounted with the Immich and Home Assistant
state directories on it (the Home Assistant one root-owned, because its
container drops all capabilities and cannot override permissions), that Home
Assistant's HTTP store trusts Traefik's X-Forwarded-For (it writes the stable
slot if not, stopping the container first), the Nextcloud data root exists and
is writable/searchable by www-data (uid 33), the AdGuard conf/work trees are
owned by uid 1000 (its container runs as uid 1000, so AdGuard's own config
rewrites stay readable by git), the baobab scan anchor (/srv/baobab) exists
on the home filesystem holding only the bind-mount targets Docker creates, and
the markets state directory is writable by uid 10001 (warns only: the dashboard
records its own chart history there because Onvista closed its chart endpoint).
It also warns when PERSONAL_SITE_URL is not an absolute URL naming one of the
personal-site router's hosts (the primary or PERSONAL_SITE_ALT_DOMAIN), and when
an alternate personal-site hostname (PERSONAL_SITE_ALT_DOMAIN) does not resolve
to the same public address as the primary one -- Traefik would request a
certificate for it and only collect failed Let's Encrypt validations.
The script reports permission fixes; it does not chmod files.
EOF
      exit 0 ;;
    *)
      echo "ERROR: unknown option: $arg (try --help)" >&2
      exit 2 ;;
  esac
done

# 1. The compose file list lives in scripts/lib/compose.sh (shared with stop-homelab.sh,
#    scripts/upgrade-nextcloud.sh and audit/lib-images.sh). Warn if a compose
#    file was added to the checkout but not to that list, so it cannot be
#    silently ignored by the merge below.
homelab_check_compose_files

# 2. Preflight: check required tools and Docker access before making changes.
for tool in docker find findmnt python3 stat sed tail; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: required command '$tool' is not installed or not in PATH." >&2
    exit 1
  fi
done
if ! docker info >/dev/null 2>&1; then
  echo "ERROR: cannot access the Docker daemon." >&2
  echo "       Start Docker and ensure this user can run 'docker'." >&2
  echo "       On hosts where only root can use the socket, run:" >&2
  echo "         sudo ./scripts/start-homelab.sh" >&2
  exit 1
fi

# Read a single known, non-secret path value from .env without printing any
# other environment values (homelab_env_value in scripts/lib/compose.sh handles the
# `export KEY=` prefix, inline comments and quotes).
env_value() {
  homelab_env_value "$1"
}

# These files are host-side secrets/state, not values to print or repair
# automatically. git-crypt protects repository contents but does not guarantee
# safe working-tree permissions after unlock or checkout.
check_private_file() {
  local path="$1" required_mode="$2" purpose mode
  purpose="$3"
  if [ ! -f "$path" ]; then
    echo "ERROR: required $purpose file '$path' is missing or is not a regular file." >&2
    exit 1
  fi
  if [ ! -s "$path" ]; then
    echo "ERROR: required $purpose file '$path' is empty." >&2
    exit 1
  fi
  mode="$(stat -c %a -- "$path")"
  if [ "$mode" != "$required_mode" ]; then
    echo "ERROR: $purpose file '$path' has mode $mode; expected $required_mode." >&2
    echo "       Correct it with: chmod $required_mode '$path'" >&2
    exit 1
  fi
}

# Same idea for directories that hold secrets or secret-bearing logs.
check_private_dir() {
  local path="$1" required_mode="$2" purpose="$3" mode
  if [ ! -d "$path" ]; then
    echo "ERROR: required $purpose directory '$path' is missing." >&2
    exit 1
  fi
  mode="$(stat -c %a -- "$path")"
  if [ "$mode" != "$required_mode" ]; then
    echo "ERROR: $purpose directory '$path' has mode $mode; expected $required_mode." >&2
    echo "       Correct it with: chmod $required_mode '$path'" >&2
    exit 1
  fi
}

if [ ! -f "$REPO_ROOT/.env" ]; then
  echo "ERROR: $REPO_ROOT/.env is missing; Compose needs it for required settings." >&2
  exit 1
fi
check_private_file "$REPO_ROOT/.env" 600 "environment/secrets"
check_private_file "$REPO_ROOT/traefik/acme.json" 600 "Traefik ACME account/certificate store"
check_private_file "$REPO_ROOT/windscribe.ovpn" 600 "OpenVPN configuration"
check_private_file "$REPO_ROOT/wireguard/wg0.json" 600 "WireGuard server/client state"
check_private_file "$REPO_ROOT/crowdsec/config/local_api_credentials.yaml" 600 "CrowdSec LAPI credentials"
check_private_dir "$REPO_ROOT/traefik/logs" 700 "Traefik access-log"

# price-fetcher bind-mounts ./price-fetcher read-only and runs fetch-prices.sh
# from it. A missing script would let Docker create an empty bind source and the
# container would crash-loop on `sh: can't open`; the script is also what keeps a
# failed Yahoo fetch (HTTP 429 in bursts from this host) from emptying
# bean_folder/prices.bean, which is gitignored and therefore unrecoverable.
if [ ! -s "$REPO_ROOT/price-fetcher/fetch-prices.sh" ]; then
  echo "ERROR: price-fetcher/fetch-prices.sh is missing or empty." >&2
  echo "       docker-compose.services.yml mounts ./price-fetcher into the" >&2
  echo "       price-fetcher container and runs that script." >&2
  exit 1
fi

# personal-site-web and personal-site-contact are built from ./personal-site and
# ./personal-site/contact. Both are multi-stage Dockerfiles that COPY the source,
# so a missing file only fails after the node/npm layers have run -- or, for a
# missing Caddyfile, produces an image that serves nothing and dies on start.
# Check the files the builds actually need, not just that the directories exist.
for site_file in \
  personal-site/Dockerfile \
  personal-site/Caddyfile \
  personal-site/package.json \
  personal-site/package-lock.json \
  personal-site/contact/Dockerfile \
  personal-site/contact/package.json \
  personal-site/contact/package-lock.json; do
  if [ ! -s "$REPO_ROOT/$site_file" ]; then
    echo "ERROR: personal-site source '$site_file' is missing or empty." >&2
    echo "       docker-compose.services.yml builds ./personal-site and" >&2
    echo "       ./personal-site/contact into the two personal-site images." >&2
    exit 1
  fi
done

# SITE_URL is a build arg, so it is baked into the canonical tags, Open Graph
# URLs, the sitemap and the RSS feed at build time, while the router hosts come
# from PERSONAL_SITE_DOMAIN / PERSONAL_SITE_ALT_DOMAIN at run time. Compose
# defaults both to user.<STREAMING_DOMAIN>, so leaving them unset is the normal
# case; setting only one of them (or the URL to a different origin) yields a site
# that renders perfectly and links to the wrong place, which nothing at runtime
# reports. Warn instead of failing: the fix is a rebuild, not a restart.
#
# Either router host is a legitimate canonical origin -- making the alternate
# name canonical is exactly a PERSONAL_SITE_URL change plus a rebuild, not a
# migration -- so the URL's host is compared against both. The scheme is checked
# separately: Astro parses the value with `new URL()`, so a bare hostname (no
# https://) fails the build with "Invalid URL" instead of emitting a wrong
# canonical, and nothing else notices until someone reads the page source.
site_domain="$(env_value PERSONAL_SITE_DOMAIN)"
site_url="$(env_value PERSONAL_SITE_URL)"
site_alt_domain="$(env_value PERSONAL_SITE_ALT_DOMAIN)"
if [ -z "$site_domain" ]; then
  streaming_domain="$(env_value STREAMING_DOMAIN)"
  if [ -n "$streaming_domain" ]; then
    site_domain="user.$streaming_domain"
  fi
fi
# Host part of SITE_URL, so a trailing slash or a path compares equal.
site_url_host="${site_url#*://}"
site_url_host="${site_url_host%%/*}"
case "$site_url" in
  '') ;; # unset: compose falls back to https://$site_domain, which is correct
  http://*|https://*)
    case "$site_url_host" in
      "$site_domain"|"$site_alt_domain") ;; # one of this router's hosts
      *)
        echo "WARNING: PERSONAL_SITE_URL ($site_url) does not match either host" >&2
        echo "         of the personal-site router (https://$site_domain)" >&2
        if [ -n "$site_alt_domain" ]; then
          echo "         or its alternate name (https://$site_alt_domain)." >&2
        fi
        echo "         SITE_URL is a build arg baked into canonical/OpenGraph/" >&2
        echo "         sitemap/RSS URLs, so the site would link to the wrong" >&2
        echo "         origin. Align them, then rebuild personal-site-web." >&2
        ;;
    esac
    ;;
  *)
    echo "WARNING: PERSONAL_SITE_URL ($site_url) has no http(s):// scheme." >&2
    echo "         SITE_URL is a build arg and Astro parses it with new URL(), so" >&2
    echo "         a bare hostname fails the personal-site build with 'Invalid" >&2
    echo "         URL'. Use https://$site_url_host (or https://$site_domain)." >&2
    ;;
esac

# An alternate hostname on the personal-site router (PERSONAL_SITE_ALT_DOMAIN)
# makes Traefik ask the same letsencrypt resolver for a certificate for it.
# HTTP-01 can only succeed while the name resolves to this host, so a name that
# is still missing (or still answering a registrar's/Cloudflare placeholder)
# just collects failed validations -- five per hostname per hour -- while the
# site keeps serving the primary name. Compare the two public A records and
# warn: the fix is a DNS change or dropping the variable, not a restart.
# site_alt_domain was read above: the SITE_URL check compares against it too.
if [ -n "$site_alt_domain" ] && [ -n "$site_domain" ] && command -v dig >/dev/null 2>&1; then
  # Only a real IPv4 answer counts: `dig +short` writes resolver errors
  # (";; communications error ...") to stdout too, and comparing those two
  # strings would warn about a DNS outage as if it were a wrong record.
  primary_public_ip="$(dig +short +time=3 +tries=1 @1.1.1.1 "$site_domain" A 2>/dev/null \
    | grep -m1 -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true)"
  alt_public_ip="$(dig +short +time=3 +tries=1 @1.1.1.1 "$site_alt_domain" A 2>/dev/null \
    | grep -m1 -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true)"
  if [ -n "$primary_public_ip" ] && [ "$alt_public_ip" != "$primary_public_ip" ]; then
    echo "WARNING: $site_alt_domain resolves to ${alt_public_ip:-nothing}, but" >&2
    echo "         $site_domain resolves to $primary_public_ip. Traefik requests a" >&2
    echo "         certificate for every host on that router, and Let's Encrypt" >&2
    echo "         cannot validate a name that does not reach this host (five failed" >&2
    echo "         validations per hostname per hour). Publish the record, or drop" >&2
    echo "         PERSONAL_SITE_ALT_DOMAIN from .env." >&2
  fi
fi

# Immich starts its Redis with --requirepass. Refuse to start without a
# password so it cannot silently come up unauthenticated.
if [ -z "$(env_value REDIS_PASSWORD)" ]; then
  echo "ERROR: REDIS_PASSWORD is not set in .env." >&2
  echo "       docker-compose.immich.yml starts immich-redis with auth on the" >&2
  echo "       internal backend-immich network. Add a strong value, e.g.:" >&2
  echo "         printf 'REDIS_PASSWORD=%s\\n' \"\$(openssl rand -base64 32)\" >> .env" >&2
  exit 1
fi

# 3. Preflight: the data drive must be a real mount before anything starts.
#    findmnt is used instead of `test -d` because an unmounted drive leaves an
#    empty directory on the root filesystem that `test -d` accepts happily —
#    containers would then write into the 122G root partition.
#    Writability is deliberately not asserted: the Immich container runs as
#    root (uid=0), and Immich's own System Integrity check reports folder
#    status at runtime.
DATA_MOUNT="/mnt/disk1"
IMMICH_UPLOAD_LOCATION="$(env_value IMMICH_UPLOAD_LOCATION)"
IMMICH_UPLOAD_LOCATION="${IMMICH_UPLOAD_LOCATION:-/mnt/disk1/immich}"
case "$IMMICH_UPLOAD_LOCATION" in
  /*) ;;
  *)
    echo "ERROR: IMMICH_UPLOAD_LOCATION must be an absolute host path." >&2
    exit 1
    ;;
esac

# Home Assistant keeps all of its state (configuration.yaml, .storage/ with the
# owner account and its tokens, the recorder database, custom_components) on
# the same drive, outside the repo: the image runs as root, and a config
# directory inside the checkout would be root-owned — the failure that once
# made `git add` refuse AdGuard's config file (see docker-compose.home.yml).
# Same rules as the Immich paths: absolute, already existing, and on the
# mounted filesystem, so an unmounted drive cannot make Docker create the
# directory on the root filesystem instead.
HOMEASSISTANT_CONFIG_DIR="$(env_value HOMEASSISTANT_CONFIG_DIR)"
HOMEASSISTANT_CONFIG_DIR="${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}"
case "$HOMEASSISTANT_CONFIG_DIR" in
  /*) ;;
  *)
    echo "ERROR: HOMEASSISTANT_CONFIG_DIR must be an absolute host path." >&2
    exit 1
    ;;
esac

if ! findmnt --mountpoint "$DATA_MOUNT" >/dev/null 2>&1; then
  echo "ERROR: $DATA_MOUNT is not a mounted filesystem." >&2
  echo "       Refusing to start - containers would write to the root filesystem." >&2
  echo "       Try: sudo mount $DATA_MOUNT" >&2
  exit 1
fi

DATA_MOUNTPOINT="$(findmnt -n -o TARGET --mountpoint "$DATA_MOUNT")"
DATA_PATHS=(
  "$IMMICH_UPLOAD_LOCATION"        # Immich upload root
  "/mnt/disk1/external_libraries"  # Immich external libraries (read-only)
  "$HOMEASSISTANT_CONFIG_DIR"      # Home Assistant state (/config)
)
for path in "${DATA_PATHS[@]}"; do
  if [ ! -d "$path" ]; then
    echo "ERROR: $path does not exist. Create it after mounting $DATA_MOUNT." >&2
    exit 1
  fi
  if [ "$(findmnt -n -o TARGET --target "$path")" != "$DATA_MOUNTPOINT" ]; then
    echo "ERROR: $path is not on the mounted filesystem at $DATA_MOUNT." >&2
    exit 1
  fi
done

# The Home Assistant image runs as root, but the compose file drops *all*
# capabilities and adds only NET_RAW — which removes CAP_DAC_OVERRIDE. Root
# inside that container can then write only where the mode/owner bits allow it,
# so a state directory owned by anyone else makes HA abort on its very first
# write:
#   PermissionError: [Errno 13] Permission denied: '/config/.ha_run.lock'
# and the container restart-loops (exit 1, seen on the first deploy 2026-11-28,
# because the directory had been created as a plain user). Refuse to start instead.
HA_OWNER="$(stat -c %u -- "$HOMEASSISTANT_CONFIG_DIR")"
HA_MODE="$(stat -c %a -- "$HOMEASSISTANT_CONFIG_DIR")"
if [ "$HA_OWNER" != "0" ]; then
  echo "ERROR: $HOMEASSISTANT_CONFIG_DIR is owned by uid $HA_OWNER, not root (0)." >&2
  echo "       Home Assistant runs as root with cap_drop: ALL, so it has no" >&2
  echo "       CAP_DAC_OVERRIDE and cannot write into a directory it does not own." >&2
  echo "       Try: sudo chown 0:0 '$HOMEASSISTANT_CONFIG_DIR'" >&2
  exit 1
fi
if ! (( (8#$HA_MODE & 0700) == 0700 )); then
  echo "ERROR: $HOMEASSISTANT_CONFIG_DIR (mode $HA_MODE) must grant root owner read, write, and search access." >&2
  echo "       Try: sudo chmod u+rwx '$HOMEASSISTANT_CONFIG_DIR'" >&2
  exit 1
fi

# Home Assistant answers *every* proxied request with "400: Bad Request" when
# Traefik's X-Forwarded-For arrives without `use_x_forwarded_for: true` plus
# `trusted_proxies`, and logs
#   ERROR ... A request from a reverse proxy was received from 172.x.y.z, but
#   your HTTP integration is not set-up for reverse proxies
# (verified 2026-11-28: router, /api/ and the WebSocket all answered 400).
# Since 2026.11 the `http:` block in configuration.yaml is not read any more: HA
# imports it once into .storage/http and every later boot obeys only that store.
# Worse, a staged config is a *trial* that auto-reverts — and restarts HA — after
# five minutes unless it is promoted in Settings -> System -> Network, so a YAML
# block or a staged config cannot be the source of truth for an unattended
# stack. This preflight owns the store instead and only ever writes the
# `stable` slot, which is exactly the promoted end state: no trial, no revert,
# no browser step. It promotes a pending trial if one exists (that is the
# post-migration state of a fresh install) and otherwise adds the two keys.
HA_CONFIG_FILE="$HOMEASSISTANT_CONFIG_DIR/configuration.yaml"
HA_HTTP_STORE="$HOMEASSISTANT_CONFIG_DIR/.storage/http"
# HA writes configuration.yaml itself on the first start, so seed the same
# upstream template (deliberately without an `http:` block, see above): an
# imported YAML block would only produce a "yaml_still_present_after_migration"
# repair. An existing file belongs to the user and is never rewritten.
if [ ! -f "$HA_CONFIG_FILE" ]; then
  if ! cat > "$HA_CONFIG_FILE" <<'HA_CONFIG'
# Loads default set of integrations. Do not remove.
default_config:

# Load frontend themes from the themes folder
frontend:
  themes: !include_dir_merge_named themes

automation: !include automations.yaml
script: !include scripts.yaml
scene: !include scenes.yaml
HA_CONFIG
  then
    echo "ERROR: cannot write $HA_CONFIG_FILE (run ./scripts/start-homelab.sh with sudo)." >&2
    exit 1
  fi
  echo "INFO: created $HA_CONFIG_FILE (Home Assistant's default template)."
fi

read -r -d '' HA_HTTP_PY <<'HA_PY' || true
import json
import os
import sys
import tempfile
from datetime import datetime, timezone

path, mode = sys.argv[1], sys.argv[2]
PROXY = "172.16.0.0/12"
DEFAULTS = {
    "server_port": 8123,
    "cors_allowed_origins": ["https://cast.home-assistant.io"],
    "login_attempts_threshold": -1,
    "ip_ban_enabled": True,
    "ssl_profile": "intermediate_v6",
    "use_x_frame_options": True,
}
STORE_DEFAULTS = {"version": 3, "minor_version": 1, "key": "http"}


def configured(conf):
    """True when this slot already trusts Traefik's X-Forwarded-For."""
    if not conf:
        return False
    trusted = conf.get("trusted_proxies") or []
    return conf.get("use_x_forwarded_for") is True and PROXY in trusted


raw = None
if os.path.exists(path):
    with open(path, encoding="utf-8") as handle:
        raw = json.load(handle)
data = (raw or {}).get("data") or {}
if configured(data.get("stable")):
    sys.exit(0)
if mode == "check":
    sys.exit(3)

if raw is None:
    raw = dict(STORE_DEFAULTS)
    raw["data"] = {"stable": dict(DEFAULTS), "pending": None}
    data = raw["data"]
stable = dict(DEFAULTS, **(data.get("stable") or {}))
pending = data.get("pending")
if configured(pending) and not pending.get("error"):
    stable = dict(pending)
    verdict = "promoted the pending config (a trial would have reverted it after 5 minutes)"
else:
    stable["use_x_forwarded_for"] = True
    proxies = list(stable.get("trusted_proxies") or [])
    if PROXY not in proxies:
        proxies.append(PROXY)
    stable["trusted_proxies"] = proxies
    verdict = "enabled use_x_forwarded_for with trusted_proxies " + PROXY
stable.setdefault("created_at", datetime.now(timezone.utc).isoformat())
stable.setdefault("error", None)
stable.setdefault("error_message", None)
raw = {**STORE_DEFAULTS, **raw}
raw["data"] = {"stable": stable, "pending": None, "yaml_migration_done": True}
os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".http.")
with os.fdopen(fd, "w", encoding="utf-8") as handle:
    json.dump(raw, handle, indent=2)
    handle.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
print(verdict)
HA_PY

if ! python3 -c "$HA_HTTP_PY" "$HA_HTTP_STORE" check; then
  # Home Assistant keeps the parsed config in memory and rewrites the store on
  # its next persist, so a running container has to be stopped before the file
  # is fixed. The `up` below brings it straight back with the repaired config.
  if [ "$(docker inspect -f '{{.State.Running}}' homeassistant 2>/dev/null || true)" = "true" ]; then
    echo "INFO: stopping homeassistant to repair its HTTP config (X-Forwarded-For)."
    docker stop homeassistant >/dev/null
  fi
  if ! HA_HTTP_VERDICT="$(python3 -c "$HA_HTTP_PY" "$HA_HTTP_STORE" write)"; then
    echo "ERROR: could not write $HA_HTTP_STORE (run ./scripts/start-homelab.sh with sudo)." >&2
    exit 1
  fi
  echo "INFO: Home Assistant HTTP config: $HA_HTTP_VERDICT"
fi

# 4. Nextcloud data directory. docker-compose.nextcloud.yml bind-mounts it at
#     /var/www/html/data and Apache runs there as www-data (uid 33). Nextcloud
#     cannot create its own data directory, and when it is missing/root-owned
#     the failure only shows up in the browser during the install wizard as
#     "Cannot create or write into the data directory /var/www/html/data".
#     Refuse to start instead, and never write into the root filesystem.
# Value must match .env, falling back to the default in the compose file.
NEXTCLOUD_DATA_DIR="$(env_value NEXTCLOUD_DATA_DIR)"
case "$NEXTCLOUD_DATA_DIR" in
  "") NEXTCLOUD_DATA_DIR="/mnt/disk2/nextcloud" ;;
  /*) ;;
  *)
    echo "ERROR: NEXTCLOUD_DATA_DIR must be an absolute host path." >&2
    exit 1
    ;;
esac

if [ ! -d "$NEXTCLOUD_DATA_DIR" ]; then
  echo "ERROR: Nextcloud data dir '$NEXTCLOUD_DATA_DIR' does not exist." >&2
  echo "       It comes from NEXTCLOUD_DATA_DIR in .env (compose default: /mnt/disk2/nextcloud)." >&2
  echo "       Nextcloud runs as www-data (uid 33) and cannot create it itself." >&2
  echo "       Either point NEXTCLOUD_DATA_DIR at the drive you actually use, or create it:" >&2
  echo "         sudo mkdir -p $NEXTCLOUD_DATA_DIR && sudo chown -R 33:33 $NEXTCLOUD_DATA_DIR" >&2
  exit 1
fi
NC_MOUNTPOINT="$(findmnt -n -o TARGET --target "$NEXTCLOUD_DATA_DIR")"
if [ "$NC_MOUNTPOINT" = "/" ]; then
  echo "ERROR: $NEXTCLOUD_DATA_DIR is on the root filesystem, not on a mounted data drive." >&2
  echo "       Mount the data drive, or point NEXTCLOUD_DATA_DIR in .env at a mounted drive." >&2
  exit 1
fi
NC_OWNER="$(stat -c %u -- "$NEXTCLOUD_DATA_DIR")"
NC_MODE="$(stat -c %a -- "$NEXTCLOUD_DATA_DIR")"
if [ "$NC_OWNER" != "33" ]; then
  echo "ERROR: $NEXTCLOUD_DATA_DIR is owned by uid $NC_OWNER, not www-data (33)." >&2
  echo "       Nextcloud would be unable to write there." >&2
  echo "       Try: sudo chown -R 33:33 $NEXTCLOUD_DATA_DIR" >&2
  exit 1
fi
if ! (( (8#$NC_MODE & 0700) == 0700 )); then
  echo "ERROR: $NEXTCLOUD_DATA_DIR (mode $NC_MODE) must grant www-data owner read, write, and search access." >&2
  echo "       Try: sudo chmod u+rwx '$NEXTCLOUD_DATA_DIR'" >&2
  exit 1
fi

# 5. Markets state directory. docker-compose.services.yml bind-mounts it at
#    /state so the chart history the service records itself survives a restart
#    (Onvista closed its chart endpoint to anonymous clients, so that history is
#    the only line source left). The container runs as uid 10001 with cap_drop
#    ALL -- no CAP_DAC_OVERRIDE -- so Docker creating the directory as root would
#    leave recording permanently off (history.writable=false in /api/healthz and
#    a "local history" chip that never appears). Warn instead of refusing: the
#    dashboard still works without it, it just forgets its line. Value must match
#    the default in the compose file; MARKETS_STATE_DIR in .env is the host path.
MARKETS_STATE_DIR="$(env_value MARKETS_STATE_DIR)"
MARKETS_STATE_DIR="${MARKETS_STATE_DIR:-/mnt/disk1/markets}"
if [ ! -d "$MARKETS_STATE_DIR" ]; then
  echo "WARNING: Markets state dir '$MARKETS_STATE_DIR' does not exist." >&2
  echo "         Docker would create it as root, which the markets user (10001)" >&2
  echo "         cannot write, so chart recording stays off and the charts stay" >&2
  echo "         empty while Onvista keeps its chart endpoint closed. Create it:" >&2
  echo "           sudo install -d -o 10001 -g 10001 -m 750 $MARKETS_STATE_DIR" >&2
elif [ "$(stat -c %u -- "$MARKETS_STATE_DIR")" != "10001" ]; then
  echo "WARNING: $MARKETS_STATE_DIR is owned by uid $(stat -c %u -- "$MARKETS_STATE_DIR")," >&2
  echo "         not the markets user (10001). Chart history recording will be off." >&2
  echo "         Fix it with: sudo chown -R 10001:10001 $MARKETS_STATE_DIR" >&2
fi

# 5b. The one ledger file markets reads (see the volume in
#     docker-compose.services.yml): price-fetcher's daily NAV series for the four
#     portfolio funds. It is gitignored, so a fresh clone has none -- but a
#     *missing* bind source is created by Docker as a root-owned directory, and
#     price-fetcher could then never write prices.bean again (its rename over a
#     directory fails) while the dashboard silently loses its densest history.
MARKETS_LEDGER="bean_folder/prices.bean"
if [ -d "$MARKETS_LEDGER" ]; then
  echo "ERROR: $MARKETS_LEDGER is a directory, not the price file." >&2
  echo "       Docker created it because the file was missing when the stack was" >&2
  echo "       started; price-fetcher cannot write there and the fund charts lose" >&2
  echo "       their history. Remove it and restart the price-fetcher:" >&2
  echo "         sudo rmdir '$MARKETS_LEDGER' && ./scripts/start-homelab.sh" >&2
  exit 1
elif [ ! -e "$MARKETS_LEDGER" ]; then
  if : >"$MARKETS_LEDGER" 2>/dev/null; then
    echo "Created empty $MARKETS_LEDGER so Docker does not take its place with a" >&2
    echo "directory; price-fetcher fills it on its next successful run. Until then" >&2
    echo "the portfolio charts use Onvista's anchors and the recorded samples." >&2
  else
    echo "WARNING: $MARKETS_LEDGER does not exist and could not be created." >&2
    echo "         The fund charts fall back to Onvista's anchors and the recorded" >&2
    echo "         samples until price-fetcher writes the file." >&2
  fi
fi
# The markets container runs as uid 10001 and reads that file across a read-only
# bind mount, while price-fetcher writes it as uid 1000. An owner-only mode is
# therefore invisible history: history.ledger.available=false, every fund chart
# back to Onvista's sparse anchors, and nothing in the dashboard explaining it
# (that is exactly what happened on 2026-12-08 -- the file was 0600, because
# mktemp creates 0600 and the writer preserved the existing mode). The third
# triad's read bit is what matters here; report it rather than chmodding a file
# price-fetcher owns.
if [ -s "$MARKETS_LEDGER" ]; then
  ledger_mode=$(stat -c %a -- "$MARKETS_LEDGER" 2>/dev/null || echo "")
  case "$ledger_mode" in
    "" | *[4567]) ;;
    *)
      echo "WARNING: $MARKETS_LEDGER is mode ${ledger_mode}: the markets container" >&2
      echo "         (uid 10001) cannot read it, so the fund charts fall back to" >&2
      echo "         Onvista's anchors. Make it world-readable:" >&2
      echo "           chmod o+r $MARKETS_LEDGER" >&2
      ;;
  esac
fi

# 6. AdGuard Home writes adguard/conf/AdGuardHome.yaml and everything under
#    adguard/work as the container user. docker-compose.home.yml runs it as uid
#    1000 because AdGuard saves through renameio — temp file in the same
#    directory, chmod 0600, rename — so as root every save produced a brand-new
#    root:root 0600 config that git, running as uid 1000, could not even open;
#    chowning it by hand was undone by the next save. A root-owned file left over
#    from an earlier root run is now unreadable for uid 1000 instead, which makes
#    AdGuard abort while parsing its config — and with :53 published that means
#    no DNS for the whole LAN. Refuse to start instead of looping on a resolver
#    that cannot read its own config.
ADGUARD_CONF_DIR="$REPO_ROOT/adguard/conf"
ADGUARD_WORK_DIR="$REPO_ROOT/adguard/work"
for adguard_dir in "$ADGUARD_CONF_DIR" "$ADGUARD_WORK_DIR"; do
  if [ ! -d "$adguard_dir" ]; then
    echo "ERROR: required AdGuard directory '$adguard_dir' is missing." >&2
    echo "       Create it for the container's user (uid 1000) with:" >&2
    echo "         sudo install -d -o 1000 -g 1000 -m 700 '$adguard_dir'" >&2
    exit 1
  fi
done
# Recursive, not just the two top-level directories: the downloaded blocklist
# copies and the query log (work/data/filters/1.txt, work/data/querylog.json*)
# were root-owned too, and uid 1000 cannot read or rewrite those either.
if ! adguard_stale="$(find "$ADGUARD_CONF_DIR" "$ADGUARD_WORK_DIR" ! -uid 1000 -print -quit 2>/dev/null)"; then
  echo "ERROR: cannot inspect '$ADGUARD_CONF_DIR' and '$ADGUARD_WORK_DIR' for their owner." >&2
  exit 1
fi
if [ -n "$adguard_stale" ]; then
  echo "ERROR: '$adguard_stale' is not owned by uid 1000." >&2
  echo "       The adguardhome container runs as uid 1000 and rewrites its config" >&2
  echo "       and data there; as root those writes produced root:root 0600 files" >&2
  echo "       that git cannot read, and a root-owned config makes AdGuard abort." >&2
  echo "       Try: sudo chown -R 1000:1000 '$ADGUARD_CONF_DIR' '$ADGUARD_WORK_DIR'" >&2
  exit 1
fi
for adguard_dir in "$ADGUARD_CONF_DIR" "$ADGUARD_WORK_DIR"; do
  adguard_mode="$(stat -c %a -- "$adguard_dir")"
  if ! (( (8#$adguard_mode & 0700) == 0700 )); then
    echo "ERROR: '$adguard_dir' (mode $adguard_mode) must grant its owner read, write, and search access." >&2
    echo "       Try: sudo chmod -R u+rwX '$adguard_dir'" >&2
    exit 1
  fi
done
ADGUARD_CONF_FILE="$ADGUARD_CONF_DIR/AdGuardHome.yaml"
if [ -e "$ADGUARD_CONF_FILE" ]; then
  adguard_mode="$(stat -c %a -- "$ADGUARD_CONF_FILE")"
  if ! (( (8#$adguard_mode & 0600) == 0600 )); then
    echo "ERROR: '$ADGUARD_CONF_FILE' (mode $adguard_mode) must be readable and writable by its owner (uid 1000)." >&2
    echo "       Try: sudo chmod u+rw '$ADGUARD_CONF_FILE'" >&2
    exit 1
  fi
fi

# 7. baobab scan anchor. docker-compose.home.yml bind-mounts a host directory
#    at /storage, with the 12 curated home trees and the data/log paths below it.
#    baobab's scanner drops children whose st_dev differs from the *scan root's*
#    device unless the scan was started with --all-file-systems
#    (baobab-scanner.vala, ScanFlags.EXCLUDE_MOUNTS), and only the startup scan
#    gets that flag: every GUI-started scan ("This Device" tiles, Reload,
#    recent locations) stops at a filesystem boundary. With /storage on the
#    container's overlayfs, each of those rescans came back as
#    "home - 4.1 kB - 1 item" although the folders were still mounted. The
#    anchor must therefore be a real directory on the *same* filesystem as the
#    trees it holds; a directory anywhere else starts up fine and then quietly
#    breaks every later rescan. It must stay empty apart from the bind targets
#    Docker creates, or host data becomes visible in the web UI under /storage.
BAOBAB_ANCHOR_DIR="/srv/baobab"
# The home directory baobab analyses — the same value docker-compose.home.yml
# mounts from (HOMELAB_HOME_DIR), read from .env so the anchor check below and
# the container agree instead of one of them pointing at a stale path.
BAOBAB_TREE_DIR="$(env_value HOMELAB_HOME_DIR)"
if [ -z "$BAOBAB_TREE_DIR" ] || [ ! -d "$BAOBAB_TREE_DIR" ]; then
  echo "ERROR: HOMELAB_HOME_DIR ('$BAOBAB_TREE_DIR') must be set in .env to the" >&2
  echo "       home directory baobab analyses (the paths docker-compose.home.yml" >&2
  echo "       mounts under /storage/home). It must exist on this host." >&2
  exit 1
fi
if [ ! -d "$BAOBAB_ANCHOR_DIR" ]; then
  echo "ERROR: baobab scan anchor '$BAOBAB_ANCHOR_DIR' does not exist." >&2
  echo "       docker-compose.home.yml mounts it at /storage, next to the trees" >&2
  echo "       baobab analyses. Create it empty and root-owned with:" >&2
  echo "         sudo mkdir -p $BAOBAB_ANCHOR_DIR" >&2
  exit 1
fi
if [ "$(stat -c %d -- "$BAOBAB_ANCHOR_DIR")" != "$(stat -c %d -- "$BAOBAB_TREE_DIR")" ]; then
  echo "ERROR: $BAOBAB_ANCHOR_DIR is not on the filesystem that holds $BAOBAB_TREE_DIR." >&2
  echo "       baobab skips directories on other devices, so every scan started" >&2
  echo "       from the web UI would report empty folder trees." >&2
  exit 1
fi

# Docker creates every bind target below /storage as an empty directory inside
# the anchor: /storage/home plus the 12 curated trees, and the disk1/disk2/log
# mount points. Those are the only entries allowed; anything else placed in the
# anchor shows up in the web UI under /storage (and, inside home/, is not
# shadowed by a read-only mount).
check_anchor_children() {
  local dir="$1" entry name
  shift
  local allowed=("$@")
  for entry in "$dir"/* "$dir"/.[!.]*; do
    if [ ! -e "$entry" ]; then
      continue
    fi
    name="${entry##*/}"
    if [ ! -d "$entry" ]; then
      echo "ERROR: '$entry' in the baobab scan anchor is not a directory." >&2
      echo "       Only empty bind-mount targets may live there." >&2
      exit 1
    fi
    case " ${allowed[*]} " in
      *" $name "*) ;;
      *)
        echo "ERROR: unexpected entry '$entry' in the baobab scan anchor." >&2
        echo "       Only the bind-mount targets Docker creates may live there" >&2
        echo "       (${allowed[*]}); anything else would be visible in the web UI" >&2
        echo "       under /storage." >&2
        exit 1
        ;;
    esac
  done
}

check_anchor_children "$BAOBAB_ANCHOR_DIR" home disk1 disk2 log
check_anchor_children "$BAOBAB_ANCHOR_DIR/home" \
  Videos Documents Downloads Pictures Music Public Desktop "Calibre Library" \
  snap .cache .vscode .vscode-server

# 8. Merge all files into a single backup file. Write atomically so an
#    interrupted/failed config render cannot truncate the existing generated file.
echo "Merging compose files into docker-compose.full.yml..."
FULL_COMPOSE_TMP="$(mktemp "$REPO_ROOT/docker-compose.full.yml.tmp.XXXXXX")"
cleanup() {
  if [ -n "${FULL_COMPOSE_TMP:-}" ]; then
    rm -f -- "$FULL_COMPOSE_TMP"
  fi
}
trap cleanup EXIT
docker compose "${HOMELAB_COMPOSE_ARGS[@]}" config --no-interpolate > "$FULL_COMPOSE_TMP"
if [ -e docker-compose.full.yml ]; then
  chmod --reference=docker-compose.full.yml "$FULL_COMPOSE_TMP"
else
  chmod 644 "$FULL_COMPOSE_TMP"
fi
mv -f -- "$FULL_COMPOSE_TMP" docker-compose.full.yml
FULL_COMPOSE_TMP=""

# 9. Pull images for registry-backed services.
#    --ignore-buildable skips `stremio` (image: my-stremio-amd:latest, built
#    locally from ./Dockerfile), so we never try to fetch an image that only
#    exists on this host; `up` below (re)builds it when it is missing.
#    --ignore-pull-failures keeps one unreachable registry from aborting the
#    whole start; the failure is still printed by compose.
if [ "$PULL_IMAGES" -eq 1 ]; then
  echo "Pulling images (skipping locally built ones)..."
  if ! docker compose "${HOMELAB_COMPOSE_ARGS[@]}" pull --ignore-buildable --ignore-pull-failures; then
    echo "WARNING: image pull failed; continuing with images already on disk." >&2
  fi
else
  echo "Skipping image pull (--no-pull)."
fi

# 10. Start the homelab. Pulling was handled explicitly above; never retry
#    registry requests during `up` (especially after a partial pull failure).
#    --remove-orphans also stops containers whose service was renamed or
#    deleted from the split compose files; without it they keep running
#    (and keep their Traefik labels) until someone prunes them by hand.
echo "Starting homelab..."
docker compose "${HOMELAB_COMPOSE_ARGS[@]}" up -d --pull never --remove-orphans

# 11. Prune dangling images. Re-pulling a moving tag (e.g. :latest) or rebuilding
#    `stremio` untags the previous image, and those accumulate over time.
#    Only dangling images are removed: images still referenced by a container
#    (including the ones just (re)created) and unused-but-tagged images are
#    left untouched. Runs after `up` so containers already point at the new
#    images and the superseded ones become unreferenced.
if [ "$PRUNE_IMAGES" -eq 1 ]; then
  echo "Pruning dangling images..."
  docker image prune -f || echo "WARNING: image prune failed (ignored)." >&2
else
  echo "Skipping image prune (--no-prune)."
fi

echo "Homelab up and docker-compose.full.yml regenerated successfully!"
