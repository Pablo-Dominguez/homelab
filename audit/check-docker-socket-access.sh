#!/usr/bin/env bash
# check-docker-socket-access.sh — Audit which containers can reach the Docker socket
#
# Checks: direct mounts of /var/run/docker.sock, socket-proxy access,
# and verifies Portainer's elevated access is documented.
#
# Usage: ./check-docker-socket-access.sh

set -euo pipefail

echo "=== Docker Socket Access Audit — $(date +%Y-%m-%d) ==="
echo ""

# Find all containers with docker.sock mounted
echo "[*] Containers with /var/run/docker.sock mount:"
docker ps --format '{{.Names}}' | while read -r container; do
  if docker inspect "$container" 2>/dev/null | grep -q "/var/run/docker.sock"; then
    mount_info=$(docker inspect "$container" --format '{{range .Mounts}}{{if eq .Source "/var/run/docker.sock"}}{{.Source}} → {{.Destination}} ({{if .RW}}RW{{else}}RO{{end}}){{end}}{{end}}' 2>/dev/null)
    echo "  $container — $mount_info"
  fi
done
echo ""

# Check socket-proxy permissions
echo "[*] socket-proxy CONTAINERS permission:"
if docker inspect docker-socket-proxy &>/dev/null; then
  perms=$(docker inspect docker-socket-proxy --format '{{range .Config.Env}}{{if eq . "CONTAINERS=1"}}CONTAINERS: 1 (minimal — only list/start/stop containers){{end}}{{end}}' 2>/dev/null)
  echo "  ${perms:-No CONTAINERS env found — check socket-proxy config}"
else
  echo "  socket-proxy container not running"
fi
echo ""

# Check for containers on docker-socket network
echo "[*] Containers on docker-socket network:"
docker network inspect docker-socket --format '{{range .Containers}}{{.Name}} ({{.IPv4Address}}){{println}}{{end}}' 2>/dev/null || echo "  docker-socket network not found"
echo ""

echo "=== Risk Assessment ==="
echo ""

# Portainer check
if docker inspect portainer &>/dev/null 2>&1; then
  if docker inspect portainer 2>/dev/null | grep -q "/var/run/docker.sock"; then
    echo "⚠️  HIGH: Portainer mounts /var/run/docker.sock directly (RW)"
    echo "    → Bypasses socket-proxy entirely"
    echo "    → Grants full Docker API access (= root on host)"
    echo "    → Mitigation: port 9000 is NOT published any more; the UI is a"
    echo "      Traefik router (https://portainer.<DOMAIN>) behind the LAN/WireGuard"
    echo "      ipallowlist + basic auth + CrowdSec. Never re-add 9000:9000."
    echo "    → Long-term: Evaluate routing through socket-proxy (may break Portainer features)"
  fi
fi

# Doku check
if docker inspect doku &>/dev/null 2>&1; then
  if docker inspect doku 2>/dev/null | grep -q "/var/run/docker.sock"; then
    echo ""
    echo "🔵 ACCEPTED: Doku mounts /var/run/docker.sock (RO)"
    echo "    → Read-only access for disk usage analysis"
    echo "    → LAN-only service (port 9090), no Traefik labels"
  fi
fi

echo ""
echo "=== Recommendations ==="
echo "1. Portainer: no host port any more — keep its Traefik router behind the"
echo "   ipallowlist + auth chain, and treat Portainer logins as root on this host"
echo "2. Add UFW rule: ufw deny from any to any port 9090"
echo "3. Consider adding docker-socket network to portainer (mitigated, not eliminated)"
