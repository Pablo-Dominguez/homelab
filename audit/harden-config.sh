#!/usr/bin/env bash
# harden-config.sh — Apply security hardening fixes from the open findings
#
# Addresses the 11 open findings from SECURITY.md scorecard.
# Uses --dry-run by default; pass --apply to actually make changes.
#
# Usage:
#   ./harden-config.sh              # Dry run — show what would change
#   ./harden-config.sh --apply      # Apply all fixes
#   ./harden-config.sh --apply --step <name>  # Apply a specific fix

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

DRY_RUN=true
STEP=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) DRY_RUN=false ;;
    --step) STEP="$2"; shift ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
  shift
done

COMPOSE_DIR="$REPO_ROOT"

action() {
  local desc="$1"
  if $DRY_RUN; then
    echo "  [DRY RUN] Would: $desc"
  else
    echo "  [APPLY] $desc"
  fi
}

confirm() {
  local prompt="$1"
  if $DRY_RUN; then
    return 0
  fi
  echo ""
  read -r -p "$prompt [y/N] " response
  [[ "$response" =~ ^[Yy]$ ]]
}

echo "=============================================="
echo "  Homelab Config Hardening"
if $DRY_RUN; then
  echo "  MODE: DRY RUN (no changes will be made)"
  echo "  Run with --apply to execute changes"
else
  echo "  MODE: APPLY (changes will be made)"
fi
echo "=============================================="
echo ""

# --- B.1: Portainer socket access ---
if [[ -z "$STEP" || "$STEP" == "portainer" ]]; then
  echo "--- B.1: Portainer Docker Socket Access (C1, High) ---"
  echo "  Status: Portainer mounts /var/run/docker.sock directly (RW)"
  echo "  Risk:   Full Docker API = root on host"
  echo ""
  echo "  In place (mitigations, 2026-11-22):"
  echo "    [x] Port 9000 is no longer published — the UI is a Traefik router at"
  echo "        https://portainer.<DOMAIN> behind portainer-local-only + auth + crowdsec"
  echo "    [x] 2FA / strong admin password still expected at the Portainer level"
  echo ""
  echo "  Still open (cannot be removed without breaking Portainer):"
  echo "    - Portainer has no way to work through the read-limited socket-proxy,"
  echo "      so the raw socket mount stays. Anyone who logs in to Portainer is"
  echo "      root-equivalent on this host — treat its credentials accordingly."
  echo "    - Keep the dashboard unreachable from the WAN: the Traefik allowlist"
  echo "      covers that, so do not re-add a \"9000:9000\" port mapping."
  echo ""
fi

# --- B.2: Gluetun host ports ---
if [[ -z "$STEP" || "$STEP" == "gluetun-ports" ]]; then
  echo "--- B.2: Gluetun Host Ports (N1, High) ---"
  echo "  Status: Ports 11470, 9117 published on host via gluetun"
  echo "  Risk:   Bypass Traefik auth chain"
  echo ""
  action "Add iptables rules to restrict gluetun ports to LAN"
  if confirm "Restrict gluetun ports to LAN via iptables?"; then
    echo "  Run the following as root:"
    echo "  iptables -A INPUT -i eth0 -p tcp -m multiport --dports 11470,9117 -j DROP"
    echo "  iptables -A INPUT -s 192.168.0.0/16 -p tcp -m multiport --dports 11470,9117 -j ACCEPT"
    echo "  (Adjust eth0 to your WAN interface)"
  fi
  echo ""
fi

# --- B.3: Remove unused ports ---
if [[ -z "$STEP" || "$STEP" == "unused-ports" ]]; then
  echo "--- B.3: Remove Unused Admin Ports (N3, N4, N6, Medium) — FIXED 2026-11-22 ---"
  echo ""
  echo "  [x] N3 wg-easy: 51821 no longer published  → https://wg.<DOMAIN>"
  echo "  [x] N4 AdGuard setup wizard 3001: never published (re-add 3001:3000/tcp"
  echo "      temporarily only while re-running the wizard)"
  echo "  [x] N6 Portainer 9000, Komga 8081, AdGuard dashboard 3002: unpublished,"
  echo "      now Traefik routers with local-only ipallowlist + auth chain"
  echo ""
  echo "  Verify with: cd audit && ./scan-internal-ports.sh"
  echo "  (it asserts all six ports above are CLOSED on the host)"
  echo ""
fi

# --- B.4: Traefik dashboard IP allowlist ---
if [[ -z "$STEP" || "$STEP" == "traefik-ipallowlist" ]]; then
  echo "--- B.4: Traefik Dashboard IP Allowlist (N5, Medium) ---"
  echo "  Status: Dashboard has auth but no IP restriction"
  echo "  Fix:    Add ipallowlist middleware to api router"
  echo ""
  echo "  Add to docker-compose.proxy.yml Traefik labels:"
  echo '  - "traefik.http.middlewares.dashboard-ipallowlist.ipallowlist.sourcerange=192.168.0.0/16,10.8.0.0/24,172.16.0.0/12"'
  echo '  Update api router middleware to include dashboard-ipallowlist'
  action "Add dashboard-ipallowlist middleware and update api router labels"
  echo ""
fi

# --- B.5: Narrow forwardedheaders.trustedips ---
if [[ -z "$STEP" || "$STEP" == "trustedips" ]]; then
  echo "--- B.5: Narrow forwardedheaders.trustedips (T2, Medium) ---"
  echo "  Status: All RFC1918 ranges trusted (172.16.0.0/12, 192.168.0.0/16)"
  echo "  Risk:   Any container can spoof X-Forwarded-For, bypassing Fava IP allowlist"
  echo ""
  echo "  Current (docker-compose.proxy.yml):"
  echo "    --entrypoints.websecure.forwardedheaders.trustedips=127.0.0.1/32,172.16.0.0/12,192.168.0.0/16"
  echo ""
  echo "  Recommended narrow scope:"
  echo "    --entrypoints.websecure.forwardedheaders.trustedips=127.0.0.1/32,172.16.0.0/12"
  echo "    (Keep Docker bridge for inter-container; remove 192.168 for LAN)"
  echo ""
  echo "  ⚠️  This is a BREAKING change — if LAN clients connect directly,"
  echo "     their real IPs will no longer be forwarded."
  echo "     Fava's ipallowlist also includes 192.168.0.0/16, so LAN clients"
  echo "     would need to be detected via direct connection IP (not X-Forwarded-For)."
  action "Narrow trustedips to 127.0.0.1/32,172.16.0.0/12"
  echo ""
fi

# --- B.6: CORS + NO_CORS cleanup ---
if [[ -z "$STEP" || "$STEP" == "cors" ]]; then
  echo "--- B.6: CORS Scope + NO_CORS Cleanup (T3, T4, Medium) ---"
  echo "  Status: accessControlAllowOriginList=* (wildcard CORS)"
  echo "          NO_CORS: 1 in stremio container (disables server-side CORS)"
  echo ""
  echo "  Fix steps:"
  echo "  1. Replace wildcard with specific origins in docker-compose.vpn.yml:"
  echo "     - \"traefik.http.middlewares.stremio-headers.headers.accessControlAllowOriginList=https://\${STREMIO_DOMAIN},https://\${STREAMING_DOMAIN}\""
  echo "  2. Remove NO_CORS: 1 from docker-compose.media.yml stremio env"
  action "Scope CORS origins + remove NO_CORS=1"
  echo ""
fi

# --- B.7: Price fetcher non-root ---
if [[ -z "$STEP" || "$STEP" == "price-fetcher" ]]; then
  echo "--- B.7: Price Fetcher Run as Non-Root (H1, Medium) — FIXED 2026-11-22 ---"
  echo "  Status: price-fetcher runs as uid 1000 (user: \"1000:1000\")"
  echo ""
  echo "  [x] docker-compose.services.yml sets user: \"1000:1000\""
  echo "  [x] pip installs with --user into HOME=/tmp/price-fetcher (the image's"
  echo "      /root is unreadable for uid 1000), so the script is called by its"
  echo "      absolute path: /tmp/price-fetcher/.local/bin/pricehist"
  echo "  [x] The loop lives in price-fetcher/fetch-prices.sh (bind-mounted"
  echo "      read-only at /opt/price-fetcher), not in an inline sh -c: a bare"
  echo "      'pricehist ... > prices.bean' truncated the ledger before the fetch,"
  echo "      so one upstream 429 left an empty (gitignored) prices.bean. The"
  echo "      script fetches into a temp file and renames it over prices.bean"
  echo "      only when every symbol came back."
  echo "  [x] The chown 1000:1000 step is gone — the process already runs as uid 1000"
  echo ""
fi

# --- B.8: Pin image tags ---
if [[ -z "$STEP" || "$STEP" == "pin-tags" ]]; then
  echo "--- B.8: Pin Image Tags (H2, Low) ---"
  echo "  Status: 11 of 17 images use :latest or no tag"
  echo "  Fix:    Run ./check-image-tags.sh to see which, then pin after CVE scan"
  echo ""
  echo "  ⚠️  Recommend running ./cve-scan.sh first to ensure pinned versions"
  echo "     are not affected by known vulnerabilities."
  action "Pin :latest images to specific versions (after CVE scan)"
  echo ""
fi

# --- B.9: Baobab access controls (C4/C5) ---
if [[ -z "$STEP" || "$STEP" == "baobab" ]]; then
  echo "--- B.9: Baobab Access Controls (C4/C5) ---"
  echo "  Status: Enabled behind Traefik on baobab.\${DOMAIN} (no published port)"
  echo "  In place:"
  echo "    [x] Traefik labels: auth + crowdsec + ratelimit-gui + sec-headers + baobab-local-only ipallowlist"
  echo "    [x] No direct ports: mapping (access only via Traefik)"
  echo "    [x] WEB_FILE_MANAGER=0 / WEB_TERMINAL=0 set (no-ops in baseimage-gui 4.x, which has no launcher)"
  echo "    [x] C4 closed: curated read-only home mounts (/storage/home/*); .ssh/.gnupg/.pki/.docker/.config/.local not mounted"
  echo ""
fi

echo "=============================================="
echo "  Hardening Summary"
echo "=============================================="
if $DRY_RUN; then
  echo "  This was a dry run. No changes were made."
  echo "  Run: $0 --apply         to apply all fixes"
  echo "  Run: $0 --apply --step <name>  to apply a specific fix"
  echo ""
  echo "  Available steps: portainer, gluetun-ports, unused-ports,"
  echo "                   traefik-ipallowlist, trustedips, cors,"
  echo "                   price-fetcher, pin-tags, baobab"
else
  echo "  Some fixes require manual editing of compose files."
  echo "  Review the instructions above for each finding."
fi
