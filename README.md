
# Homelab Setup Guide

## 1. Network & WiFi Setup

Before the software can work, your router must know exactly where to send incoming "knocks" from the internet.

* **Static IP (DHCP Reservation):**
    * Navigate to your router settings: `LAN -> Enlace DHCP` (DHCP Binding).
    * Assign the IP **192.168.1.100** to your server's MAC address. This ensures your server never "moves" if the power goes out.


* **Port Forwarding:**
Set up **two** rules to allow traffic through the firewall:
    1. **HTTP (Port 80):** Required for Let's Encrypt to verify you own the domain.
    * WAN Port: `80` | LAN Host IP: `192.168.1.100` | LAN Port: `80` | Protocol: `TCP`


    2. **HTTPS (Port 443):** For all your secure encrypted traffic.
    * WAN Port: `443` | LAN Host IP: `192.168.1.100` | LAN Port: `443` | Protocol: `TCP`





## 2. ISP Configuration

Most home connections in Spain (Digi, Orange, etc.) use **CGNAT**, which makes your home invisible to the internet.

* **The Fix:** Contact your ISP and request to be removed from CGNAT.
* **Verification:** Compare the "WAN IP" in your router with the result of `curl ifconfig.me`. They **must match** for this setup to work.

## 3. DynDNS Setup (No-IP)

Since your home IP changes periodically, No-IP acts as a "pointer."

1. Create a free account at [No-IP](https://www.no-ip.com/).
2. Create a hostname (e.g., `example.ddns.net`).
3. Configure the ddns on the wifi router.
4. Add your credentials to your `.env` file:
```bash
DOMAIN=example.ddns.net
NOIP_USERNAME=your-email@example.com
NOIP_PASSWORD=your-password
CROWDSEC_API_KEY= (Generate this in step 4)

```



## 4. Compose & Security Initialization

Traefik is very strict about security. If the certificate file is "too readable," it will refuse to start.

```bash
# Create the log and acme files
mkdir -p ./traefik/logs ./crowdsec/data ./crowdsec/config
sudo touch ./traefik/acme.json

# Lock down permissions (Owner Read/Write only)
sudo chmod 600 ./traefik/acme.json

# Launch the stack
sudo docker compose up -d

# Generate your CrowdSec API Key (Wait 30s for startup first)
sudo docker exec crowdsec cscli bouncers add traefik-bouncer

# Generate traefik key with
echo $(htpasswd -nb NEW_USER NEW_PASSWORD) | sed -e s/\\$/\\$\\$/g

# Add it to the YAML (replace hash)
- "traefik.http.middlewares.auth.basicauth.users=NEW_USER:$$apr1$$REDACTED"
```

To see the logs, run `tail -f ./traefik/logs/access.log`.

*Take the output key from the last command and paste it into your `.env` as `CROWDSEC_API_KEY`, then run `sudo docker compose up -d` again to apply.*

---

# Understanding the Architecture

Your `docker-compose.yml` is divided into four functional "layers" that work together:

### **Layer 1: The Shield (Socket Proxy)**

The **Docker Socket** is the "brain" of your computer. Usually, Traefik needs to talk to it to see your containers.

* **Its Job:** It sits between Traefik and your Docker engine. It filters Traefik's requests, allowing it to see container names but **blocking** it from being able to delete containers or shut down your host.

### **Layer 2: The Gateway (Traefik)**

This is your traffic controller.

* **Entrypoints:** It listens on 80 (HTTP) and automatically upgrades everyone to 443 (HTTPS).
* **ACME Resolver:** It automatically talks to Let's Encrypt to get your SSL padlocks.
* **Middleware Chain:** This is your security "filter." Every request must pass through:
1. **CrowdSec:** Is this IP on a global blacklist of hackers?
2. **RateLimit:** Is this user sending too many requests too fast?
3. **Sec-Headers:** Forces the browser to use maximum security settings.
4. **Basic Auth:** Asks for your `armona` username and password.



### **Layer 3: The Brain (CrowdSec)**

Think of this as a digital security guard that reads your logs.

* **Its Job:** It watches `access.log`. If it sees someone trying to guess your password or scanning for vulnerabilities, it tells Traefik to instantly "ban" that IP address.

### **Layer 4: The Identity (No-IP)**

* **Its Job:** This small container wakes up every 30 minutes, checks your home's current public IP, and tells No-IP's servers: *"Hey, if anyone looks for `example.ddns.net`, send them to this IP address."*

---

**Everything is now ready. Would you like me to show you how to add a simple "Hello World" service to test the routing?**

# Applications specific configurations

## Stremio

- We need to use `image: tsaridas/stremio-docker:latest`.
- We need to add the following lines to `stremio-data/server-settings.json`:
```json
  "baseUrl": "https://stremio.example.duckdns.org",
  "remoteHttps": "stremio.example.duckdns.org",
  "cors": true,
``` 

- Beware of firewall blocking: `sudo ufw allow 11470/tcp && sudo ufw reload`.

- Maybe hide stremio from 5G. Not unsafe anyway.


## Wireguard

- Generate password hash with [this link](https://github.com/wg-easy/wg-easy/blob/v14/How_to_generate_an_bcrypt_hash.md)

## CrowdSec

Acts as a bouncer so I don't get DDoSed

## Gluetun

Generate Gluetun keys for Cloudflare WARP with the following command:
OR use cj service.

```
docker run -it --rm \
  -v $(pwd)/warp:/warp \
  neilpang/wgcf-docker \
  sh -c "wgcf register --accept-tos && wgcf generate"
```

## Redis & Mongo

They can be moved to an internal network, so they are not exposed to the whole internet. Create a sepparate network for these services, and add it to gluetun.

Is knightcrawler the only service that needs redis? If so, move

# Moving stack to new server

Requirements:
- Main files: `docker-compose.yml` and `.env`.
- Secondary files: credentials for VPN of wcfg or windscribe (cj)

Steps:
1. Clone repo. Include secret files.
2. Set up ports:
```bash
# Web Traffic (HTTP)
sudo ufw allow 80/tcp

# Secure Web Traffic (HTTPS)
sudo ufw allow 443/tcp

# WireGuard VPN (UDP)
sudo ufw allow 51820/udp
```
3. Most likely, port 53 is being used by `systemd-resolved`. Mask it with `sudo nano /etc/systemd/resolved.conf` and adding:
```toml
[Resolve]
DNS=1.1.1.1 8.8.8.8
DNSStudListener=no
```
Reload soft link with: `sudo ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf` and reload service with `sudo systemctl restart systemd-resolved` 
4. Modify local IP of the wifi forwarded ports. 
5. Move acme.json file from traefik
5. `sudo docker compose up -d`
