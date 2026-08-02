# VPN Privacy Audit — Homelab

> Dedicated ISP privacy report: verifies that media/torrent traffic is invisible to your ISP.
> All checks use the `audit/vpn-privacy-audit.sh` master script.

_Generated: 2026-08-02_

---

## Why This Matters

Your ISP can legally monitor, throttle, and sell data about your internet activity. The following services handle torrent indexing and media streaming — activity that many ISPs monitor or restrict:

| Service | Purpose | Network Path |
|---------|---------|-------------|
| `stremio-server` | Media streaming + transcoding | `network_mode: service:gluetun` |
| `jackett` | Torrent indexer aggregator | `network_mode: service:gluetun` |
| `flaresolverr` | Cloudflare challenge solver | `network_mode: service:gluetun` |
| `comet` | Stremio addon → Jackett bridge | `proxy_network` (reaches Jackett via gluetun) |

All four services must have their traffic exit through the Windscribe VPN tunnel — never through your ISP's IP address.

---

## Leak Vectors

### 1. Kill Switch Failure

**Risk:** If the VPN tunnel drops, containers might fall back to the host's network, exposing traffic to your ISP.

**Test:** `./audit/test-vpn-killswitch.sh`
- Pauses the gluetun container (simulating VPN drop)
- Verifies ALL containers sharing gluetun's network lose internet connectivity
- Verifies connectivity returns when gluetun is unpaused

**Expected:** All containers become unreachable during VPN pause.

**Gluetun's built-in protection:** The `FIREWALL_OUTBOUND_SUBNETS` setting restricts outbound traffic to `127.0.0.1/32,172.16.0.0/12,192.168.0.0/16` — meaning only LAN and Docker internal traffic can exit outside the VPN. Internet-bound traffic is dropped if the VPN is down.

---

### 2. DNS Leak

**Risk:** Even if traffic goes through the VPN, DNS queries might go to your ISP's resolver (or AdGuard Home), revealing which domains you access.

**Test:** `./audit/test-dns-leak.sh`
- Reads `/etc/resolv.conf` from inside gluetun and VPN-bound containers
- Resolves test domains and identifies the DNS server
- Checks whether AdGuard Home on the LAN is reachable for DNS from within gluetun

**Expected:** DNS server should be the VPN provider's, not your ISP's (e.g., NOT `192.168.1.1`, NOT `8.8.8.8`).

**Gluetun configuration:** Gluetun's built-in DNS uses the VPN provider's DNS by default. The `GLUETUN_FAMILY=ipv4` setting prevents IPv6 DNS leaks.

---

### 3. IPv6 Leak

**Risk:** IPv6 operates independently of IPv4 iptables rules. If your ISP provides IPv6, traffic could bypass the VPN entirely via IPv6.

**Test:** `./audit/test-ipv6-leak.sh`
- Checks for IPv6 addresses inside gluetun
- Tests IPv6 connectivity (`curl -6`)
- Checks host-level IPv6

**Expected:** No IPv6 connectivity from inside gluetun. `GLUETUN_FAMILY=ipv4` ensures IPv6 is disabled.

**Host-level mitigation:** If the host has IPv6, containers might still use it. Options:
1. Disable IPv6 on host: `sysctl -w net.ipv6.conf.all.disable_ipv6=1`
2. Disable IPv6 in Docker daemon config

---

### 4. Traffic Egress Outside Tunnel

**Risk:** Packets from VPN-bound containers could appear on the physical network interface, bypassing the `tun0` VPN tunnel.

**Test:** `./audit/test-traffic-egress.sh`
- Captures packets on the physical interface while generating traffic from gluetun
- Verifies the `tun0` interface exists inside gluetun
- Checks iptables FORWARD chain rules

**Expected:** No VPN-bound container traffic on the physical NIC. All outbound packets go through `tun0`.

---

### 5. Gluetun Firewall Integrity

**Risk:** Misconfigured iptables rules could allow traffic to bypass the kill switch.

**Test:** `./audit/audit-gluetun-firewall.sh`
- Dumps full iptables rules from inside gluetun
- Checks INPUT, OUTPUT, and FORWARD chains
- Verifies DROP/REJECT exists as final rule in OUTPUT chain
- Compares configured ports against expected service ports

**Expected findings:**
- ✅ INPUT chain allows only expected ports (11470, 8080, 9117, 3000)
- ✅ OUTPUT chain has DROP as final rule
- ✅ No catch-all ACCEPT before DROP rules
- ✅ FIREWALL_OUTBOUND_SUBNETS restricts to LAN only

---

### 6. VPN IP Verification

**Risk:** The VPN might connect but route traffic through a server in the wrong country, or the IP might be from your ISP (double-NAT scenario).

**Test:** `./audit/verify-vpn-ip.sh`
- Queries `ifconfig.co` from inside gluetun
- Compares against host's direct IP
- Cross-checks from jackett container

**Expected:** VPN egress IP differs from host IP AND is in the expected VPN provider's range.

---

## ISP Visibility: What They Can vs Can't See

### What Your ISP CAN See

| Layer | Visible to ISP | Hidden by VPN |
|-------|---------------|---------------|
| **Traffic volume** | Encrypted traffic to Windscribe IP (via port 443/1194) | — |
| **Connection timing** | When the VPN is connected | — |
| **Bandwidth usage** | Total data transferred through VPN tunnel | — |
| **Packet size patterns** | Encrypted OpenVPN packets | — |
| **DNS queries** | Only VPN connection DNS (if not using IP), not media-related queries | ✅ All media DNS |
| **Specific sites** | — | ✅ All torrent indexers |
| **Content** | — | ✅ All media streams |
| **Real destination IPs** | — | ✅ All media services |

### What Your ISP CANNOT See

- Which torrent indexers you search
- What media you stream
- DNS queries for torrent/media sites
- The real destination of your traffic
- The content of any data transferred

---

## Running the Audit

```bash
# Full VPN privacy check (all 6 tests)
./audit/vpn-privacy-audit.sh

# Individual tests
./audit/verify-vpn-ip.sh              # Quick IP check
./audit/verify-vpn-ip.sh --watch      # Continuous monitoring (every 60s)
./audit/test-vpn-killswitch.sh        # Kill switch test (disruptive — pauses gluetun)
./audit/test-dns-leak.sh              # DNS leak check
./audit/test-ipv6-leak.sh             # IPv6 leak check
./audit/test-traffic-egress.sh        # Traffic egress check (needs sudo)
./audit/audit-gluetun-firewall.sh     # Firewall rules audit

# Quick mode (skip tcpdump)
./audit/vpn-privacy-audit.sh --quick
```

---

## Recommendations

### Immediate

1. Verify kill switch works: `./audit/test-vpn-killswitch.sh`
2. Verify DNS not leaking: `./audit/test-dns-leak.sh`
3. Confirm VPN IP: `./audit/verify-vpn-ip.sh`

### Short-term

4. Add daily VPN IP verification cron job (see `audit/README.md`)
5. Pin gluetun to a specific version tag (currently `:latest`)
6. Consider adding a health check alert if VPN IP matches ISP IP

### Long-term

7. Monitor gluetun release notes for firewall-related changes
8. Consider a secondary VPN provider as fallback
9. Implement kill-switch verification as part of `tests/status/` health checks

---

## Appendix: Gluetun Configuration Reference

From `docker-compose.vpn.yml`:

```yaml
gluetun:
  image: qmcgaw/gluetun:latest
  cap_add:
    - NET_ADMIN
  environment:
    VPN_SERVICE_PROVIDER: custom
    VPN_TYPE: openvpn
    OPENVPN_CUSTOM_CONFIG: "/gluetun/custom.conf"
    FIREWALL_OUTBOUND_SUBNETS: 127.0.0.1/32,172.16.0.0/12,192.168.0.0/16,239.255.255.250/32
    FIREWALL_INPUT_PORTS: 11470,8080,9117,3000,8191
    GLUETUN_FAMILY: ipv4
```

Services sharing gluetun's network:
```yaml
stremio:     network_mode: "service:gluetun"
flaresolverr: network_mode: "service:gluetun"
jackett:     network_mode: "service:gluetun"
```
