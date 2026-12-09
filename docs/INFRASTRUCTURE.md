# Homelab Infrastructure Map

> **What this is.** A Mermaid picture of the stack as it is actually deployed,
> derived from the nine split compose files (merge order owned by `scripts/lib/compose.sh`)
> and checked on 2026-11-30 by merging those files with
> `docker compose --env-file /dev/null … config --no-interpolate -q` (exact command
> at the end of this file), then rendering every block against a Mermaid server.
> `AGENTS.md` is the operational ground truth, `ARCHITECTURE.md` explains the
> reasoning, `SECURITY.md` tracks the posture — this file is the diagram.
>
> **Rendering.** GitHub/GitLab render Mermaid inline; in VS Code use a Markdown
> preview with Mermaid support; otherwise paste a block into <https://mermaid.live>.
>
> **Reading the diagrams.** A box is a container, a *card* that groups the
> containers named inside it, a host path, or — in 1.2 — a whole Docker
> network listing its members. Arrows follow the direction traffic flows and are
> labelled with what crosses them; one arrow into a card stands for every route
> that ends in that group, because section 3 lists all 14 routers individually.

## 1. Topology

### 1.1 Traffic at a glance

Five layers — clients, edge, apps, state — with the containers folded into cards,
so one arrow stands for a whole group. `socket-proxy`, `duckdns` and
`price-fetcher` carry no user traffic and only appear in 1.2.

```mermaid
flowchart LR
  subgraph clients["Clients"]
    direction TB
    lan["LAN clients<br/>192.168.1.0/24"]
    wg["WireGuard clients<br/>10.8.0.0/24"]
    remote["Internet clients<br/>WAN IP"]
    stremio_clients["Stremio player<br/>+ comet addon"]
  end

  subgraph edge["Edge — what the router forwards to"]
    direction TB
    dns["AdGuard Home :53<br/>blocklists · LAN rewrites"]
    router["Router / NAT<br/>forwards 80 · 443 · 51820"]
    traefik["Traefik :443<br/>routers · middlewares · ACME"]
    crowdsec["CrowdSec<br/>bouncer + LAPI"]
    wg_easy["wg-easy v14<br/>tunnel :51820 · UI :51821"]
  end

  subgraph apps["Apps — one Compose project, 27 containers"]
    direction TB
    admin["Admin and tools<br/>portainer · adguard · komga<br/>baobab · traefik dashboard"]
    personal["Personal data<br/>fava · markets · immich · nextcloud<br/>homeassistant"]
    media["Media<br/>gluetun · stremio-server · jackett<br/>flaresolverr · comet"]
    lanonly["LAN only — no router<br/>homepage :3005 · doku :9090"]
  end

  subgraph state["State"]
    direction TB
    dbs["Postgres + Redis<br/>backend-* networks"]
    disks["/mnt/disk1 · /mnt/disk2<br/>repo volumes"]
    gpu["AMD GPU<br/>VA-API transcode"]
  end

  net["Internet<br/>indexers · trackers · peers"]

  lan -->|"DNS :53"| dns
  lan -->|"HTTPS :443"| traefik
  lan -->|"HTTP :3005 / :9090"| lanonly
  wg -->|"UDP 51820"| router
  remote -->|"TCP 80 / 443"| router
  stremio_clients -->|"HTTPS"| router
  router -->|"DNAT 80/443"| traefik
  router -->|"DNAT 51820"| wg_easy
  wg_easy -->|"client DNS → host :53"| dns
  wg_easy -->|"client HTTPS → host :443"| traefik
  traefik -->|"is this IP banned?"| crowdsec
  traefik -->|"routed hosts"| admin
  traefik -->|"routed hosts"| personal
  traefik -->|"routed hosts"| media
  personal -->|"SQL · Redis"| dbs
  personal -->|"data files"| disks
  media -->|"torrents + scrapes (VPN)"| net
  media -->|"transcode"| gpu

  classDef cl fill:#eef2ff,stroke:#4f46e5,color:#1e1b4b
  classDef eg fill:#fef3c7,stroke:#b45309,color:#451a03
  classDef ap fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
  classDef st fill:#fae8ff,stroke:#a21caf,color:#4a044e
  class lan,wg,remote,stremio_clients,net cl
  class dns,router,traefik,crowdsec,wg_easy eg
  class admin,personal,media,lanonly ap
  class dbs,disks,gpu st
```

Colours: indigo = clients and external endpoints, amber = edge and security,
blue = the Compose app group, purple = state (databases, disks, hardware).

Read left to right: a request is normally *client → AdGuard for the name
→ Traefik for the route → a card of backends → a database or a disk*.
The two paths that deliberately do not go through Traefik are drawn too:
`homepage` and `doku` on their own host ports, and the media card reaching
indexers and peers through the VPN.

### 1.2 Zones — which container is on which network

One box per Docker network with its exact members; only the links that cross a
network boundary are drawn.

```mermaid
flowchart LR
  clients["Clients<br/>LAN · WireGuard · WAN"]

  pn["proxy_network — bridge, the edge<br/>traefik · crowdsec · gluetun · wg-easy · adguard<br/>portainer · komga · baobab · fava · markets · homepage<br/>doku · nextcloud-app · immich-server · immich-ml<br/>homeassistant"]

  sk["docker-socket — internal<br/>socket-proxy · traefik · homepage"]
  cn["comet-net — bridge<br/>traefik · gluetun · comet"]
  bi["backend-immich — internal<br/>immich-postgres · immich-redis"]
  bn["backend-nextcloud — internal<br/>nextcloud-postgres · nextcloud-redis"]
  ns["gluetun netns — no own IP<br/>stremio · jackett · flaresolverr"]
  df["default bridge — egress only<br/>duckdns · price-fetcher"]
  net["Internet<br/>DuckDNS · Let's Encrypt · indexers"]

  clients -->|"DNAT 80 / 443 / 51820"| pn
  pn -->|"Docker API"| sk
  pn <-->|"traefik + gluetun"| cn
  pn -->|"immich-server, dual-homed"| bi
  pn -->|"nextcloud-app, dual-homed"| bn
  pn -->|"gluetun publishes :11470 / :9117"| ns
  df -->|"DDNS updates + quotes"| net
  ns -->|"VPN egress"| net

  classDef zone fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
  classDef iso fill:#fae8ff,stroke:#a21caf,color:#4a044e
  classDef out fill:#eef2ff,stroke:#4f46e5,color:#1e1b4b
  class pn,cn,df zone
  class sk,bi,bn,ns iso
  class clients,net out
```

Purple boxes are `internal: true` or a shared netns, which is why only
`immich-server`/`nextcloud-app` can reach their databases and why nothing outside
`comet-net` reaches Comet. Flags and purpose per network, ports, routers,
`depends_on` and the paths behind the mount points are the tables in sections 2,
3, 6 and 7.

## 2. Docker networks

| Network | Flags | Members | Purpose |
|---------|-------|---------|---------|
| `proxy_network` (compose name `proxy`) | bridge, the only edge | `traefik`, `crowdsec`, `gluetun`, `wg-easy`, `adguardhome`, `homepage`, `portainer`, `doku`, `baobab-web`, `fava`, `markets`, `komga`, `nextcloud-app`, `immich-server`, `immich-machine-learning`, `homeassistant` | Everything Traefik routes. `homepage`/`doku` are members only for egress — they have no router. |
| `docker-socket` | `internal: true` | `socket-proxy`, `traefik`, `homepage` | Docker API only. No gateway, so nothing here can reach the internet. |
| `comet-net` | bridge | `traefik`, `gluetun`, `comet` | Dedicated edge for Comet, which has no Traefik IP allowlist. It can reach nothing else in the stack. |
| `backend-immich` | `internal: true` | `immich-server`, `immich-postgres`, `immich-redis` | Postgres/Redis isolated from the edge; only the API server is dual-homed. |
| `backend-nextcloud` | `internal: true` | `nextcloud-app`, `nextcloud-postgres`, `nextcloud-redis` | Same pattern for Nextcloud. |
| `default` (per project) | bridge | `duckdns`, `price-fetcher` | Services that only need outbound internet. |
| gluetun's netns | `network_mode: service:gluetun` | `stremio`, `jackett`, `flaresolverr` | No own IP and no network entry: all traffic exits through the VPN, ports are reachable only via gluetun (`11470`, `9117`). |

Dual-homed containers (`immich-server`, `nextcloud-app`) and every other routed
container carry `traefik.docker.network=proxy_network`; without it the Docker
provider can pick the `backend-*` IP, which Docker's isolation chains DROP
(30 s dial timeout → 504).

## 3. Exposure

### Host-published ports

| Port | Proto | Container | Notes |
|------|-------|-----------|-------|
| 80, 443 | tcp | `traefik` | `mode: host`, HTTP→HTTPS redirect, ACME HTTP-01 |
| 53 | tcp+udp | `adguardhome` | LAN DNS; must answer before/without Traefik |
| 51820 | udp | `wg-easy` | WireGuard tunnel (DNATed by Docker, not an INPUT/`DOCKER-USER` case) |
| 3005 | tcp | `homepage` | LAN only, no Traefik labels |
| 9090 | tcp | `doku` | LAN only, no Traefik labels |
| 11470 | tcp | `gluetun` | Stremio API **directly**, bypassing Traefik middlewares |
| 9117 | tcp | `gluetun` | Jackett UI/API **directly**, bypassing Traefik middlewares |

### Traefik routers

`${ADMIN_DOMAIN}` is optional and defaults to `${STREAMING_DOMAIN}` (only that
wildcard is rewritten by AdGuard; a `${DOMAIN}` subdomain would hairpin and get 403).

| Router | Host rule | Backend:port | Middleware chain (label order) | Authentication |
|--------|-----------|--------------|-------------------------------|----------------|
| `api` (dashboard) | `${DOMAIN}` + `/dashboard` or `/api` | `api@internal` | `traefik-dashboard-local-only, crowdsec, ratelimit, sec-headers, auth` | basic auth + allowlist |
| `stremio-web` | `${STREMIO_DOMAIN}` | `gluetun:11470` | `crowdsec, ratelimit, sec-headers, auth, stremio-headers` | basic auth |
| `stremio-api` | `${STREAMING_DOMAIN}` (all paths) | `gluetun:11470` | `crowdsec, ratelimit, sec-headers, stremio-api-local-only, stremio-headers` | allowlist only — players cannot send basic auth |
| `comet` | `${STREMIO_JACKETT_DOMAIN}` | `comet:3000` | `crowdsec, ratelimit, sec-headers` | Comet `PUBLIC_API_TOKEN` + `/configure` password |
| `komga` | `komga.<ADMIN_DOMAIN>` | `komga:25600` | `komga-local-only, crowdsec, ratelimit, sec-headers` | Komga login / OPDS only |
| `wg` | `wg.<ADMIN_DOMAIN>` | `wg-easy:51821` | `wg-local-only, auth, crowdsec, ratelimit, sec-headers` | basic auth + wg-easy password |
| `adguard` | `adguard.<ADMIN_DOMAIN>` | `adguardhome:80` | `adguard-local-only, auth, crowdsec, ratelimit, sec-headers` | basic auth + AdGuard login |
| `portainer` | `portainer.<ADMIN_DOMAIN>` | `portainer:9000` | `portainer-local-only, auth, crowdsec, ratelimit, sec-headers` | basic auth + Portainer login |
| `baobab` | `${BAOBAB_DOMAIN}` | `baobab-web:5800` | `baobab-local-only, auth, crowdsec, ratelimit-gui, sec-headers` | basic auth |
| `fava` | `${FAVA_DOMAIN}` | `fava:5000` | `fava-local-only, auth, sec-headers, crowdsec` | basic auth |
| `markets` | `${MARKETS_DOMAIN:-markets.${STREAMING_DOMAIN}}` | `markets:8080` | `markets-local-only, auth, crowdsec, ratelimit, sec-headers` | basic auth |
| `immich` | `${IMMICH_DOMAIN}` | `immich-server:2283` | `immich-local-only, auth, sec-headers, crowdsec` | basic auth + Immich login |
| `nextcloud` | `${DOMAIN}` + `PathPrefix(/nextcloud)`, priority 100 | `nextcloud-app:80` | `nextcloud-local-only, crowdsec, nextcloud-ratelimit, nextcloud-headers, nextcloud-strip-prefix` | Nextcloud login (no basic auth) |
| `homeassistant` | `${HOMEASSISTANT_DOMAIN:-homeassistant.${STREAMING_DOMAIN}}` | `homeassistant:8123` | `homeassistant-local-only, crowdsec, ratelimit-gui, sec-headers` | HA login (companion apps cannot answer basic auth) |

`ratelimit` = 20 req/s, burst 50. `ratelimit-gui` = 150 req/s, burst 300, used by
`baobab` and `homeassistant` because one page load fires dozens of assets and then
opens a WebSocket. `nextcloud-ratelimit` = 100 req/s, burst 500.

## 4. Request lifecycle (one HTTPS request)

```mermaid
sequenceDiagram
    autonumber
    actor C as Browser / app (LAN or WireGuard)
    participant DNS as AdGuard Home :53
    participant T as Traefik :443
    participant CS as CrowdSec LAPI :8080
    participant MW as Traefik middlewares
    participant B as Backend container
    participant DB as backend-* Postgres / Redis

    C->>DNS: query fava.${FAVA_DOMAIN}
    DNS-->>C: 192.168.1.100 (wildcard rewrite)
    C->>T: TLS handshake + HTTPS request
    T->>CS: bouncer: is this source banned?
    CS-->>T: allow, or answer 403
    T->>MW: fava-local-only, auth, sec-headers, crowdsec (this router's order)
    MW-->>T: 403 (IP) / 401 (auth) / 429 (rate) / pass
    T->>B: HTTP/1.1 to service:port over proxy_network
    B->>DB: SQL / Redis — only possible on backend-*
    DB-->>B: rows / cache entries
    B-->>C: response, TLS terminated at Traefik

    Note over T: Certificates come from the letsencrypt resolver<br/>(ACME HTTP-01 on :80) and live in traefik/acme.json
    Note over C,T: Middleware order differs per router — see the table in section 3
```

A request that arrives before a certificate exists gets Traefik's default
self-signed cert until the ACME challenge completes; `check_tls_cert` in
`tests/status/` therefore re-polls for up to `TLS_WAIT_SECONDS`.

## 5. Media pipeline (Stremio + Comet + Jackett through the VPN)

```mermaid
flowchart LR
  SC["Stremio client<br/>addon: comet"] -->|"manifest · stream · player requests"| TR["Traefik"]
  TR -->|"addon router, token-gated"| CO["comet :3000"]
  TR -->|"web UI (basic auth)<br/>streaming API (IP allowlist)"| SRV["stremio-server :11470<br/>gluetun netns"]
  CO -->|"torrent search :9117"| GL["gluetun<br/>comet-net"]
  GL -->|"jackett lives in this netns"| JK["jackett :9117"]
  JK -->|"Cloudflare challenge :8191"| FS["flaresolverr :8191"]
  JK -->|"indexer scrapes"| NET["Internet<br/>indexers · trackers · peers"]
  FS -->|"solved challenges"| NET
  SRV -->|"tracker / peer traffic"| NET
  GL -.->|"OpenVPN (Windscribe), kill switch"| NET
  SRV -->|"VA-API transcode"| GPU["AMD GPU<br/>/dev/dri · /dev/kfd"]
  CO -.->|"startup gate: Jackett /health"| JK
```

`comet` is **not** VPN-bound: it runs on `comet-net` and reaches Jackett through
`http://gluetun:9117`, so only the scrape/stream traffic (Jackett, FlareSolverr,
Stremio) leaves through the tunnel. The addon URL lives in the Stremio client, so
changing `PUBLIC_API_TOKEN` or the host means re-installing it from
`https://${STREMIO_JACKETT_DOMAIN}/configure`.

## 6. Startup dependencies (`depends_on`)

| Service | Waits for | Why |
|---------|-----------|-----|
| `stremio` | `gluetun` healthy | It has no network stack of its own; starting before the tunnel is up would leak. |
| `jackett`, `flaresolverr` | `gluetun` started | Same shared netns. |
| `comet` | `jackett` healthy (`/health`) | Otherwise it caches an empty indexer list and scrapes nothing until `INDEXER_MANAGER_UPDATE_INTERVAL` (300 s). |
| `fava` | `price-fetcher` started, `restart: true` | Ensures `prices.bean` exists before the ledger is served. |
| `immich-server` | `immich-postgres` + `immich-redis` healthy | Migrations need the DB; caching needs Redis. |
| `nextcloud-app` | `nextcloud-postgres` + `nextcloud-redis` healthy | Install/upgrade path. |

## 7. Persistent data (selected)

| Host path / volume | Container | Mode | Notes |
|--------------------|-----------|------|-------|
| `/mnt/disk1/immich` (`${IMMICH_UPLOAD_LOCATION}`) | `immich-server` | rw | Upload root; must resolve onto the mounted drive (preflighted) |
| `/mnt/disk1/external_libraries` | `immich-server` | ro | Indexed in place; the `:ro` is load-bearing |
| `/mnt/disk1/homeassistant` (`${HOMEASSISTANT_CONFIG_DIR}`) | `homeassistant` | rw | Whole HA state incl. `.storage/`; must be root-owned (preflighted) |
| `/mnt/disk1/markets` (`${MARKETS_STATE_DIR}`) | `markets` | rw | Chart history the service records itself (`history/<id>.jsonl`) plus the dated anchors it backfills from Onvista's `performance_values` (`history/<id>.anchors.json`); must be uid 10001 (preflighted) |
| `/mnt/disk2/nextcloud` (`${NEXTCLOUD_DATA_DIR}`) | `nextcloud-app` | rw | Must be uid 33 (`www-data`) before first start |
| volume `nextcloud-html` | `nextcloud-app` | rw | Webroot + `config.php`; never an anonymous volume |
| `./bean_folder` | `fava`, `price-fetcher` | rw | Ledger + generated `prices.bean` (uid 1000) |
| `./wireguard` | `wg-easy` | rw | `wg0.conf` / `wg0.json`, git-crypt |
| `./traefik/acme.json` | `traefik` | rw | Certificates, git-crypt, mode 600 |
| `./traefik/logs` | `traefik` (rw), `crowdsec` (ro) | — | Access log is CrowdSec's acquisition source |
| `./traefik/dynamic` | `traefik` | ro | `tls.yml` TLS 1.2 floor via the file provider |
| `./adguard/conf`, `./adguard/work` | `adguardhome` | rw | uid 1000 recursively (renameio rewrites); `conf/` is git-crypt |
| `/srv/baobab` + curated `/home/<user>/*`, `/mnt/disk1`, `/mnt/disk2`, `/var/log` | `baobab-web` | ro (anchor rw) | `/srv/baobab` is the scan anchor on the home filesystem; credential dirs are not mounted |
| `./immich-data/postgres`, `./nextcloud-data/postgres` | the DBs | rw | Only the DB services mount them |

## 8. Compose file map

| File | Services |
|------|----------|
| `docker-compose.base.yml` | networks: `proxy` → `proxy_network`, `docker-socket`, `backend-immich`, `backend-nextcloud`, `comet-net` |
| `docker-compose.proxy.yml` | `socket-proxy`, `traefik`, `crowdsec` |
| `docker-compose.vpn.yml` | `duckdns`, `wg-easy`, `gluetun` (the `stremio-web` / `stremio-api` routers live on gluetun's labels) |
| `docker-compose.media.yml` | `stremio`, `flaresolverr`, `jackett`, `comet`, `komga` |
| `docker-compose.home.yml` | `adguardhome`, `homepage`, `portainer`, `doku`, `baobab-web` |
| `docker-compose.services.yml` | `fava`, `markets`, `price-fetcher` |
| `docker-compose.immich.yml` | `immich-server`, `immich-machine-learning`, `immich-postgres`, `immich-redis` |
| `docker-compose.nextcloud.yml` | `nextcloud-app`, `nextcloud-postgres`, `nextcloud-redis` |
| `docker-compose.homeassistant.yml` | `homeassistant` |

The merge order is defined once in `scripts/lib/compose.sh`; `docker-compose.full.yml` is
generated by `./scripts/start-homelab.sh` and must not be edited.

## 9. What the graph makes obvious (and why)

- **Only Traefik is on the WAN edge.** 80/443 and 51820 are the only router
  forwards; `11470`/`9117` are published by gluetun and therefore reachable
  directly — the deliberate Stremio/Jackett bypass tracked in `SECURITY.md`.
- **`homepage` (3005) and `doku` (9090) sit outside the routing arrows on
  purpose** — no Traefik labels, LAN only.
- **Five routers carry no `auth`** (`stremio-api`, `comet`, `komga`, `nextcloud`,
  `homeassistant`): their clients (Stremio player, addon, OPDS readers,
  Nextcloud desktop, HA companion apps) cannot answer HTTP basic auth. The
  `*-local-only` allowlists, CrowdSec and each app's own login are the controls.
- **Datastores have no edge path.** `immich-postgres`/`immich-redis` and
  `nextcloud-postgres`/`nextcloud-redis` are on `internal: true` networks; the
  only route in the graph is through the app container.
- **Container → host traffic hits UFW's INPUT chain, not `DOCKER-USER`.**
  `wg-easy` forwards client DNS to `192.168.1.100:53` and client HTTPS to
  `192.168.1.100:443`, which arrives from the Docker bridge; without the
  `ufw allow from 172.16.0.0/12 to 192.168.1.100` rules installed by
  `./scripts/firewall-docker-user.sh --install-system`, the tunnel looks "up" and every
  page fails. `/etc/docker/daemon.json` also points every container's resolver at
  AdGuard, so the same rules keep ad-blocking effective.
- **DNS decides reachability.** A LAN client must resolve the admin names through
  AdGuard (`*.<STREAMING_DOMAIN>` → `192.168.1.100`). Resolving them through
  public DNS yields the WAN IP, hairpins, and the allowlist correctly answers
  `403` — the 2026-11-22 outage, not a broken router.

Verification for this document:

```bash
source scripts/lib/compose.sh
docker compose "${HOMELAB_COMPOSE_ARGS[@]}" config -q            # repo unlocked
# or, independent of .env, the documented 9-file merge:
docker compose --env-file /dev/null -f docker-compose.base.yml -f docker-compose.proxy.yml \
  -f docker-compose.vpn.yml -f docker-compose.media.yml -f docker-compose.home.yml \
  -f docker-compose.services.yml -f docker-compose.immich.yml -f docker-compose.nextcloud.yml \
  -f docker-compose.homeassistant.yml config --no-interpolate -q
```
