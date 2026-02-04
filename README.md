Guide for setup

## Wifi setup

- Static IP: Get dhcp reservation on router: LAN -> Enlace DHCP
- Port forwarding: Set up TWO rules (80 and 443) as follows:
Rule 2: HTTPS (For your secure apps)
Dirección IP del host WAN: Leave this Empty or set to 0.0.0.0.

Puerto WAN: 443

Puerto de host LAN: 443

Dirección IP del host LAN: 192.168.1.100

Protocolo: TCP

## ISP Config

Pay 1$ for CGNat deactivation.

## DynDNS setup

Set up no-ip
Add them to .env file.

## Compose setup

chmod 600 ./traefik/acme.json

