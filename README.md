# Ultimate Homelab & Media Stack

This repository contains an enterprise-grade, self-hosted media and services stack. It utilizes Docker, Traefik (with Let's Encrypt HTTPS), CrowdSec for security, and Gluetun to route P2P media traffic securely through a VPN tunnel.

## 1. Network & Router Setup

Before the software can work, your router must know exactly where to send incoming "knocks" from the internet.

* **Static IP (DHCP Reservation):**
    * Navigate to your router settings (e.g., `LAN -> Enlace DHCP` or DHCP Binding).
    * Assign the IP **192.168.1.100** (or your preferred local IP) to your server's MAC address. This ensures your server never "moves" on reboot.
* **Port Forwarding:**
    Set up **two** rules to allow traffic through your router's firewall:
    1. **HTTP (Port 80):** Required for Let's Encrypt to verify you own the domain. (WAN `80` -> LAN `80` on `192.168.1.100`, TCP).
    2. **HTTPS (Port 443):** For all secure, encrypted traffic. (WAN `443` -> LAN `443` on `192.168.1.100`, TCP).
* **ISP Configuration (CGNAT):**
    Most home connections in Spain (Digi, Orange, etc.) use **CGNAT**, making your home invisible to the internet. Contact your ISP and request to be removed from CGNAT. Verify this by ensuring the "WAN IP" in your router matches the result of `curl ifconfig.me`.

## 2. Dynamic DNS (DuckDNS / No-IP)

Since standard residential IPs change periodically, DDNS acts as a permanent pointer.

1. Create a free account at [DuckDNS](https://www.duckdns.org/).
2. Create a hostname (e.g., `example.duckdns.org`).
3. Add your credentials to your `.env` file so the DDNS container can auto-update your IP.

## 3. VPN Configuration (Gluetun)

Gluetun acts as a secure tunnel for containers (like Stremio) that need their traffic hidden. You need a valid WireGuard configuration file from your VPN provider (e.g., Windscribe) or Cloudflare WARP.

**To generate WARP keys via Docker:**
```bash
docker run -it --rm \
  -v $(pwd)/warp:/warp \
  neilpang/wgcf-docker \
  sh -c "wgcf register --accept-tos && wgcf generate"
```
Place the resulting configurations in your root directory, but **do not commit them to Git**. Update your `docker-compose.yml` to point Gluetun to these files.

## 4. Initialization & Security

Traefik is strictly configured. If the Let's Encrypt certificate file is "too readable" by the system, Traefik will refuse to boot.

```bash
# Create the log and acme files
mkdir -p ./traefik/logs ./crowdsec/data ./crowdsec/config
sudo touch ./traefik/acme.json

# Lock down permissions (Critical for Traefik)
sudo chmod 600 ./traefik/acme.json

# Launch the stack
sudo docker compose up -d

# Generate your CrowdSec API Key (Wait 30s for startup first)
sudo docker exec crowdsec cscli bouncers add traefik-bouncer

# Generate a basic auth password hash for Traefik dashboards
echo $(htpasswd -nb NEW_USER NEW_PASSWORD) | sed -e s/\\$/\\$\\$/g
```
*Take the output from the `cscli` command and paste it into your `.env` as `CROWDSEC_API_KEY`. Take the output from the `htpasswd` command and add it to Traefik's basic auth middleware labels in your `docker-compose.yml`.*

## 5. Application Specifics

### Stremio Server
- The server uses `image: tsaridas/stremio-docker:latest`.
- To ensure external devices (phones, TVs) can connect over the custom domain, ensure `stremio-data/` folder exists.
- **Mobile Troubleshooting:** If the native Android/iOS Stremio app throws codec errors ("Unsupported stream source"), switch the mobile app's Default Video Player to `libVLC` or use the external VLC app. Alternatively, load the web UI (`https://example.duckdns.org`) in Chrome/Safari and "Add to Home Screen" for a flawless web-app experience.

### Internal Databases (Redis & Mongo)
To prevent exposing databases to the wider Docker network or the internet, Redis and MongoDB are placed on an isolated internal Docker network. Only the specific apps that require them (e.g., Knightcrawler) are attached to this isolated network.

---

## Moving the Stack to a New Server

To migrate this exact setup to a new Ubuntu/Debian machine, follow this checklist:

1. **Clone the Repo:** `git clone <your-repo-url>`
2. **Transfer Secrets:** Manually copy your `.env`, VPN `.conf` files, and `traefik/acme.json` (to preserve your Let's Encrypt limits) from the old server to the new one. 
3. **Open the Local Firewall:**
```bash
sudo ufw allow 80/tcp    # Web Traffic
sudo ufw allow 443/tcp   # Secure HTTPS
sudo ufw allow 51820/udp # WireGuard
sudo ufw allow 11470/tcp # Stremio Direct (Optional)
sudo ufw reload
```
4. **Fix Port 53 Conflict:** `systemd-resolved` usually hogs port 53, which will block AdGuard/Pi-Hole containers from starting. Free it up:
    * `sudo nano /etc/systemd/resolved.conf`
    * Add/Modify:
      ```toml
      [Resolve]
      DNS=1.1.1.1 8.8.8.8
      DNSStubListener=no
      ```
    * Reload the soft link: `sudo ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf`
    * Restart the service: `sudo systemctl restart systemd-resolved`
5. **Update Router:** Change your router's Port Forwarding rules to point to the *new* server's local IP address.
6. **Launch:** `sudo docker compose up -d`

---

## 🚀 Future Improvement: The Tailscale Architecture

Currently, this setup relies on opening Port 443 to the public internet. While protected by Traefik and CrowdSec, it still exposes the Stremio server to automated web crawlers and potential unauthenticated access. 

**The Upgrade Plan:** Migrate from open ports + DDNS to **Tailscale**.

Tailscale is a zero-config WireGuard mesh network. Implementing it would drastically alter and secure the architecture:
1. **Close All Router Ports:** Remove the 80 and 443 port forwards from the router. The server becomes completely invisible to the public internet.
2. **Drop DDNS:** No-IP/DuckDNS are no longer needed. 
3. **Install Tailscale:** Run Tailscale on the server and on any client devices (phones, laptops, TVs).
4. **MagicDNS:** Devices connect to the server using Tailscale's secure, static MagicDNS IP addresses, entirely bypassing CGNAT and ISP restrictions.
5. **Fixes Hairpinning:** Tailscale bypasses the "NAT loopback" router errors that standard `wg-easy` tunnels cause, allowing seamless transition between Local Wi-Fi and 5G cellular without dropping Stremio streams. 

*Until Tailscale is implemented, the server relies on Security by Obscurity. Monitor disk usage and CrowdSec logs periodically.*