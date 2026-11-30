# Homelab Infrastructure Map

> **What this is.** A Mermaid picture of the stack as it is actually deployed,
> derived from the nine split compose files (merge order owned by `lib/compose.sh`)
> and checked on 2026-11-30 by merging those files with
> `docker compose --env-file /dev/null … config --no-interpolate -q` (exact command
> at the end of this file), then rendering every block against a Mermaid server.
> `AGENTS.md` is the operational ground truth, `ARCHITECTURE.md` explains the
> reasoning, `SECURITY.md` tracks the posture — this file is the diagram.
>
> **Rendering.** GitHub/GitLab render Mermaid inline; in VS Code use a Markdown
> preview with Mermaid support; otherwise paste a block into <https://mermaid.live>.
>
> **Reading the graph.** Nodes are containers unless shaped as a cylinder/diamond
> (host path, Docker volume, hardware). Solid arrows are traffic; dashed arrows are
> control or state (config files, DNS answers, `depends_on`, log analysis). A
> `subgraph` is network membership — it is not an extra hop, so `traefik` reaches a
> backend over `proxy_network` in every routed case.

## 1. Full topology

```mermaid
flowchart TB
  %% ======================= external world =======================
  subgraph ext["Internet"]
    direction TB
    lan_clients["LAN clients<br/>192.168.1.0/24"]
    wg_clients["Remote clients<br/>WireGuard 10.8.0.0/24"]
    wan_clients["Internet clients<br/>WAN IP"]
    stremio_clients["Stremio clients<br/>addon + player"]
    duckdns_ext["DuckDNS<br/>public A records"]
    letsencrypt["Let's Encrypt<br/>ACME HTTP-01"]
    windscribe["Windscribe<br/>OpenVPN endpoint"]
    yahoo["Yahoo Finance"]
  end

  router["Home router / NAT<br/>forwarded: 80/tcp · 443/tcp · 51820/udp"]

  %% ======================= host =======================
  subgraph host["Host 192.168.1.100 — one Compose project, 9 files"]
    subgraph proxy["proxy_network — the only edge network"]
      traefik["traefik v3.7.13<br/>:80 redirect → :443 TLS<br/>routers · middlewares · ACME"]
      crowdsec["crowdsec v1.8.1<br/>IDS + LAPI :8080"]
      wg_easy["wg-easy v14<br/>:51820/udp · UI :51821"]
      adguard["adguardhome<br/>DNS :53 tcp+udp · UI :80<br/>blocklists + DNS rewrites"]
      homepage["homepage :3000<br/>LAN-only :3005"]
      portainer["portainer :9000<br/>raw Docker socket"]
      doku["doku :9090<br/>disk usage"]
      baobab["baobab-web :5800<br/>noVNC disk analyser"]
      fava["fava :5000<br/>Beancount ledger UI"]
      markets["markets :8080<br/>portfolio dashboard"]
      komga["komga :25600<br/>comics + OPDS"]
      nextcloud_app["nextcloud-app :80<br/>path /nextcloud"]
      immich_server["immich-server :2283"]
      immich_ml["immich-machine-learning"]
      homeassistant["homeassistant :8123<br/>pinned 2026.11.3"]

      subgraph vpnnetns["gluetun netns — no own IP, reachable only via gluetun's ports"]
        gluetun["gluetun<br/>OpenVPN client + kill switch<br/>publishes :11470 and :9117"]
        stremio_server["stremio-server :11470<br/>custom image · ffmpeg VA-API"]
        jackett["jackett :9117"]
        flaresolverr["flaresolverr :8191"]
      end
    end

    subgraph cometnet["comet-net — isolated edge"]
      comet["comet :3000<br/>Stremio addon · /s/TOKEN"]
    end

    subgraph socknet["docker-socket — internal"]
      socket_proxy["socket-proxy :2375<br/>CONTAINERS=1"]
    end

    subgraph bim["backend-immich — internal, no gateway"]
      immich_pg[("immich-postgres<br/>pgvector/pg17 :5432")]
      immich_redis[("immich-redis<br/>redis 7 · requirepass")]
    end

    subgraph bnc["backend-nextcloud — internal, no gateway"]
      nc_pg[("nextcloud-postgres<br/>postgres 16 :5432")]
      nc_redis[("nextcloud-redis<br/>redis 7 · no auth")]
    end

    subgraph egress["default bridge — outbound only"]
      duckdns_svc["duckdns<br/>DDNS updater"]
      price_fetcher["price-fetcher<br/>uid 1000 · 24 h loop"]
    end

    docker_engine["Docker Engine<br/>/var/run/docker.sock"]

    subgraph storage["Host storage (outside the repo)"]
      disk1[("/mnt/disk1<br/>Immich uploads · HA state · external libs")]
      disk2[("/mnt/disk2<br/>Nextcloud user data")]
      srv_baobab[("/srv/baobab<br/>scan anchor · home fs")]
      bean_folder[("/bean_folder<br/>main.bean + prices.bean")]
      nc_html[("volume nextcloud-html<br/>Nextcloud webroot")]
      acme[("traefik/acme.json<br/>git-crypt")]
      wg_cfg[("wireguard/wg0.*<br/>git-crypt")]
      gpu{{"AMD GPU<br/>/dev/dri · /dev/kfd"}}
    end
  end
  %% ======================= ingress =======================
  lan_clients -->|"DNS :53"| adguard
  adguard -.->|"answers: *.${STREAMING_DOMAIN} → 192.168.1.100<br/>and the ${DOMAIN} apex → 192.168.1.100"| lan_clients
  lan_clients -->|"HTTPS :443 direct (host-mode entrypoint)"| traefik
  wan_clients -->|"TCP 80 / 443"| router
  stremio_clients -->|"HTTPS addon + player"| router
  wg_clients -->|"UDP 51820"| router
  router -->|"DNAT 80/443"| traefik
  router -->|"DNAT 51820/udp"| wg_easy
  letsencrypt -.->|"HTTP-01 validation on :80"| router
  duckdns_svc -->|"HTTPS DDNS update"| duckdns_ext
  duckdns_ext -.->|"public DNS: any subname → WAN IP"| wan_clients

  %% ======================= control plane =======================
  traefik -->|"Docker provider tcp://socket-proxy:2375"| socket_proxy
  socket_proxy -->|"/var/run/docker.sock (ro)"| docker_engine
  traefik -->|"bouncer → LAPI :8080"| crowdsec
  crowdsec -.->|"analyzes traefik/logs (ro)"| traefik
  traefik -.->|"certificates ↔ ACME state"| acme
  homepage -->|"container widgets"| socket_proxy
  portainer -->|"/var/run/docker.sock (rw)"| docker_engine
  doku -->|"socket + /var/lib/docker (ro)"| docker_engine

  %% ======================= Traefik routers =======================
  traefik -->|"fava.${FAVA_DOMAIN}"| fava
  traefik -->|"markets.${STREAMING_DOMAIN}"| markets
  traefik -->|"komga.${ADMIN_DOMAIN}"| komga
  traefik -->|"${DOMAIN}/nextcloud (priority 100)"| nextcloud_app
  traefik -->|"${IMMICH_DOMAIN}"| immich_server
  traefik -->|"${HOMEASSISTANT_DOMAIN}"| homeassistant
  traefik -->|"adguard.${ADMIN_DOMAIN}"| adguard
  traefik -->|"portainer.${ADMIN_DOMAIN}"| portainer
  traefik -->|"wg.${ADMIN_DOMAIN}"| wg_easy
  traefik -->|"${BAOBAB_DOMAIN}"| baobab
  traefik -->|"${STREAMING_DOMAIN} + ${STREMIO_DOMAIN} → gluetun:11470"| gluetun
  traefik -->|"${STREMIO_JACKETT_DOMAIN}"| comet
  lan_clients -->|"HTTP :3005 — no Traefik labels"| homepage
  lan_clients -->|"HTTP :9090 — no Traefik labels"| doku

  %% ======================= remote access =======================
  wg_easy -->|"client DNS → 192.168.1.100:53<br/>(UFW INPUT allows 172.16/12)"| adguard
  wg_easy -->|"NAT → host :443"| traefik
  %% ======================= media / VPN =======================
  gluetun -->|"OpenVPN"| windscribe
  stremio_server -.->|"depends_on: gluetun healthy<br/>shares gluetun's netns"| gluetun
  jackett -.->|"depends_on: gluetun started<br/>shares gluetun's netns"| gluetun
  flaresolverr -.->|"depends_on: gluetun started<br/>shares gluetun's netns"| gluetun
  comet -->|"Jackett API :9117 over comet-net"| gluetun
  jackett -->|"Cloudflare challenges :8191"| flaresolverr
  comet -.->|"addon URL installed in the client"| stremio_clients
  fava -.->|"depends_on: started (restart on change)"| price_fetcher
  price_fetcher -->|"HTTPS quotes"| yahoo

  %% ======================= data plane =======================
  immich_server -->|"SQL :5432 · service_healthy"| immich_pg
  immich_server -->|"Redis :6379 · requirepass"| immich_redis
  immich_server -->|"inference :3003"| immich_ml
  nextcloud_app -->|"SQL :5432 · service_healthy"| nc_pg
  nextcloud_app -->|"Redis :6379 · service_healthy"| nc_redis

  %% ======================= storage =======================
  immich_server -.->|"upload root (rw)<br/>external_libraries (ro)"| disk1
  homeassistant -.->|"/config (rw) — root-owned dir"| disk1
  baobab -->|"scan root /storage<br/>(rw anchor, same fs as /home)"| srv_baobab
  baobab -.->|"ro: /storage/disk1"| disk1
  baobab -.->|"ro: /storage/disk2"| disk2
  nextcloud_app -.->|"/data (rw) — uid 33"| disk2
  nextcloud_app -.->|"webroot"| nc_html
  fava -.->|"/app/data (rw)"| bean_folder
  price_fetcher -->|"writes prices.bean every 24 h"| bean_folder
  wg_easy -.->|"wg0.conf · wg0.json"| wg_cfg
  stremio_server -->|"VA-API transcode"| gpu

  %% ======================= styling =======================
  classDef ext fill:#eef2ff,stroke:#4f46e5,color:#1e1b4b
  classDef ingress fill:#fef3c7,stroke:#b45309,color:#451a03
  classDef app fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
  classDef lanonly fill:#fee2e2,stroke:#b91c1c,color:#450a0a
  classDef vpn fill:#dcfce7,stroke:#15803d,color:#052e16
  classDef data fill:#fae8ff,stroke:#a21caf,color:#4a044e
  classDef store fill:#f1f5f9,stroke:#475569,color:#0f172a

  class lan_clients,wg_clients,wan_clients,stremio_clients,duckdns_ext,letsencrypt,windscribe,yahoo ext
  class traefik,crowdsec,socket_proxy ingress
  class adguard,portainer,baobab,fava,markets,komga,nextcloud_app,immich_server,immich_ml,homeassistant,comet app
  class homepage,doku lanonly
  class wg_easy,gluetun,stremio_server,jackett,flaresolverr vpn
  class immich_pg,immich_redis,nc_pg,nc_redis data
  class disk1,disk2,srv_baobab,bean_folder,nc_html,acme,wg_cfg,gpu store
```

Colours: amber = ingress/security, green = VPN path, red = LAN-only
(no Traefik labels), purple = datastore, blue = routed app, indigo = external.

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
| `/mnt/disk2/nextcloud` (`${NEXTCLOUD_DATA_DIR}`) | `nextcloud-app` | rw | Must be uid 33 (`www-data`) before first start |
| volume `nextcloud-html` | `nextcloud-app` | rw | Webroot + `config.php`; never an anonymous volume |
| `./bean_folder` | `fava`, `price-fetcher` | rw | Ledger + generated `prices.bean` (uid 1000) |
| `./wireguard` | `wg-easy` | rw | `wg0.conf` / `wg0.json`, git-crypt |
| `./traefik/acme.json` | `traefik` | rw | Certificates, git-crypt, mode 600 |
| `./traefik/logs` | `traefik` (rw), `crowdsec` (ro) | — | Access log is CrowdSec's acquisition source |
| `./traefik/dynamic` | `traefik` | ro | `tls.yml` TLS 1.2 floor via the file provider |
| `./adguard/conf`, `./adguard/work` | `adguardhome` | rw | uid 1000 recursively (renameio rewrites); `conf/` is git-crypt |
| `/srv/baobab` + curated `/home/user/*`, `/mnt/disk1`, `/mnt/disk2`, `/var/log` | `baobab-web` | ro (anchor rw) | `/srv/baobab` is the scan anchor on the home filesystem; credential dirs are not mounted |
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

The merge order is defined once in `lib/compose.sh`; `docker-compose.full.yml` is
generated by `./start-homelab.sh` and must not be edited.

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
  `./firewall-docker-user.sh --install-system`, the tunnel looks "up" and every
  page fails. `/etc/docker/daemon.json` also points every container's resolver at
  AdGuard, so the same rules keep ad-blocking effective.
- **DNS decides reachability.** A LAN client must resolve the admin names through
  AdGuard (`*.<STREAMING_DOMAIN>` → `192.168.1.100`). Resolving them through
  public DNS yields the WAN IP, hairpins, and the allowlist correctly answers
  `403` — the 2026-11-22 outage, not a broken router.

Verification for this document:

```bash
source lib/compose.sh
docker compose "${HOMELAB_COMPOSE_ARGS[@]}" config -q            # repo unlocked
# or, independent of .env, the documented 9-file merge:
docker compose --env-file /dev/null -f docker-compose.base.yml -f docker-compose.proxy.yml \
  -f docker-compose.vpn.yml -f docker-compose.media.yml -f docker-compose.home.yml \
  -f docker-compose.services.yml -f docker-compose.immich.yml -f docker-compose.nextcloud.yml \
  -f docker-compose.homeassistant.yml config --no-interpolate -q
```
