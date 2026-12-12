# Homelab Security Report

_Last reviewed: 2026-12-08_

---

## Legend

| Symbol | Meaning |
|--------|---------|
| ✅ | Resolved / mitigated |
| ⚠️ | Open — action required |
| 🔵 | Accepted risk / intentional trade-off |

---

## Publication gate — 2026-12-08

This repository is **public since 2026-12-08** (redaction pass and history
rewrite the same day). This section records what that required, and what a
reader should
**not** conclude from it: the report below is the security posture of the
*deployed host*, and publishing the code does not harden it.

**Verified before flipping visibility**

- **No secret was ever committed in plaintext.** Every stored blob of every
  git-crypt-protected path (`.env`, `traefik/acme.json`, `wireguard/wg0.conf`,
  `windscribe.ovpn`, `adguard/conf/AdGuardHome.yaml`,
  `homepage/config/services.yaml`) begins with the `\0GITCRYPT` header in all
  192 commits that touch it — zero plaintext blobs. A blob-level scan of the
  whole history (`git cat-file --batch` over `git rev-list --all --objects`)
  finds no PEM private key, no OpenVPN client config, no bcrypt hash literal and
  no occurrence of the DuckDNS token value.
- **Generated files are no longer tracked.** `docker-compose.full.yml` (its
  interpolated output carries every secret-shaped value in plaintext) and
  `stremio-data/server-settings.json` were removed from the index and are
  ignored.
- **Identifiers were replaced by placeholders** in every unencrypted file: the
  host address is `192.168.1.100`, domains are `example.duckdns.org`, home paths
  are `$HOME`/`HOMELAB_HOME_DIR`. The real values survive only inside the
  git-crypt-protected files, which is where they belong.

**History rewrite — executed 2026-12-08**

The committed *tree* was clean after the redaction; the *history* was not. The
identifiers were still in plaintext blobs from before it, and a blob scan also
turned up two real credential **hashes**, so the history was rewritten with five
`git filter-repo` passes. Every ref now has new SHAs and `main`/`dev` were
force-pushed, so any other checkout must be re-cloned (or `reset --hard`ed).

**A force-push does not unpublish.** GitHub retains every pull request's head
commit under `refs/pull/N/head`, so the pre-rewrite commits stay fetchable by SHA
and their *Files changed* pages keep rendering the old file contents. Measured
against the real repository on 2026-12-08, after the force-push, the ten retained
PR heads still served the live `TRAEFIK_BASIC_AUTH_USERS` **and**
`WG_PASSWORD_HASH` digests (both inside the pre-split `docker-compose.yml`), 516
lines carrying the real LAN address, the basic-auth account name, the DDNS names
and 866 home-path lines. GitHub offers no "delete this PR" API and a closed PR
cannot be removed, so the *repository* has to be replaced, not rewritten:
either delete and recreate it (a fresh repo has no PR refs) or publish a new one
under a new name and archive the old. See the fourth trap below for the check.

**What was actually done:** the old repository was renamed to
`Pablo-Dominguez/homelab-private` and archived (it keeps its ten pre-rewrite PRs,
still private, and is disposable once nothing needs them), and a fresh
`Pablo-Dominguez/homelab` was created from the rewritten commits, pushed
(`dev` and `main`), verified with an anonymous clone, opened as a `dev → main`
PR and then made public. The published repository therefore contains no
pre-rewrite object at all: an anonymous `ls-remote` lists `HEAD`, `dev`, `main`
and that one PR, nothing else.

**Decision 2026-12-08: keep `homelab-private`, do not delete it.** It stays
archived and private, so the retained PR heads are only reachable by an
authenticated owner — the exposure is a private copy of the old history, not a
public one. It therefore needs no further scrub, and it must **not** be
un-archived, renamed back or made public.

**Both disclosed digests were rotated on 2026-12-08**, so the retained copies
authenticate nothing even to someone who can read them: `TRAEFIK_BASIC_AUTH_USERS`
(APR1 → bcrypt `$2b$10$`) and `WG_PASSWORD_HASH` (bcrypt `$2a$10$`). The new
values live only in `.env` (git-crypt) plus a `0600` note outside the repo
(`${XDG_STATE_HOME:-$HOME/.local/state}/homelab/rotated-credentials-*.txt`, to be
copied into a password manager and deleted). `.env` keeps the Compose-doubled
`$$` form because compose-go's dotenv collapses each `$$` to a literal `$`
(`dotenv/parser.go`, `expandEscapes`) — a single-`$` hash would be
indistinguishable to the parser only by accident, and the doubling is the
documented shape (`env.example`). Verified against `docker compose config`: the
label renders `user:$$2b$$…` in the *printed* config, which is the renderer
re-escaping the single-`$` value the container actually receives. The hash only
matters when the container is recreated, so `traefik` and `wg-easy` must be
`up -d --force-recreate`d before the old values stop working; the previous
passwords keep working in a running container until then.

The plaintext password exists **only** in that note — `.env` holds a bcrypt hash,
which is not reversible — so a lost Traefik password means rotating, not
recovering. That is now one command: `./scripts/set-traefik-password.sh` (bcrypt cost 10,
every `$` doubled for Compose, `.env` rewritten atomically at mode 600 and read
back, `up -d --force-recreate traefik`, then a `401`/`2xx` probe of
`adguard.<ADMIN_DOMAIN>`); the by-hand equivalent is
`htpasswd -nbB -C 10 <user> '<password>'` with the `$`s doubled manually, which
is exactly where the escaping mistakes come from. `WG_PASSWORD_HASH` is still
manual: set it, then `up -d --force-recreate wg-easy`.

| Pass | Rule | Effect |
|---|---|---|
| 1 | `--replace-text` + `--replace-message`: addresses, DuckDNS/DDNS names, home path, account name, device name, CV filename | identifiers → the placeholders below |
| 2 | `--filename-callback`: `…-cv.pdf` → `cv.pdf` | a **path** matched as well; `--replace-text` only rewrites contents |
| 3 | bcrypt (`$$2a$$…`) and the WireGuard public key literals | `WG_PASSWORD_HASH` → `$$2y$$REDACTED`, peer key → `<REDACTED_WG_PUBLIC_KEY>` |
| 4 | APR1 (`$apr1$…`) | Traefik basic-auth hashes → `$$apr1$$REDACTED` |

Placeholders, matching what the working tree already used: the LAN address →
`192.168.1.100`, the WAN address → `203.0.113.10` (RFC 5737 TEST-NET-3), every
DuckDNS name → `example.ddns.net` (with the same `stremio.`/`beans.` subdomain
shapes the docs already used), the private indexer's name → `jackett.example`,
the WireGuard client's device name → `client1`, the host home directory →
`/home/user`, and the account name → `user`. The original literals are
deliberately **not** repeated here: a document that lists what was redacted
re-publishes it.

**Two real credentials were in that history, which is why this was not
optional**: an APR1 hash matching the one in the live `.env`
(`TRAEFIK_BASIC_AUTH_USERS` — the HTTP basic-auth password guarding Portainer,
AdGuard, wg-easy, Fava, markets and baobab) and the wg-easy `WG_PASSWORD_HASH`.
Both digests were confirmed (escape-agnostically: Compose doubles every `$`, so
the escaped and unescaped spellings differ and a substring search for the `.env`
value misses both) in the pre-rewrite `docker-compose.yml` that GitHub still
served under the old repository's `refs/pull/*`. Neither was ever in a *public*
place — the repository was private throughout — but both survive in the archived
repository and in the pre-filter bundle, so treat them as disclosed and
**rotate them**: a publication gate before 2026-12-08, ordinary hygiene after it.

Verification after the rewrite (2026-12-08): across every reachable object —
blobs **and** tree entries — and every commit message, the LAN/WAN addresses,
DuckDNS/DDNS names, home path, device name, CV name, PEM/OpenVPN headers, bcrypt
and APR1 hashes all return **zero** hits; the only UUID-shaped strings left
outside git-crypt ciphertext are the zero placeholder in `env.example`. Repeated
against the *published* repository the same day, from an anonymous clone: zero
identifier lines, neither live password digest present, all nine protected paths
`\0GITCRYPT`, and `docker-compose.full.yml`/`*.bak`/`server-settings.json` not
tracked. The pre-rewrite state is kept outside the repo as a bundle
(`${XDG_STATE_HOME:-$HOME/.local/state}/homelab/pre-filter-backup/`, mode `600`)
— a secret-bearing artifact that no longer has a purpose now that the repository
has been replaced, and should be deleted.

Four traps worth keeping:

- `--replace-text` matches file **contents only**; a name that sits in a *path*
  needs `--filename-callback`.
- **Python `re` has no POSIX character classes.** A rule written
  `[^[:space:]"',<>]` is parsed as a class that ends at the first `]`, so it
  matched nothing at all — the first purge pass reported success while every
  APR1 hash survived. Spell the class out: `[^ \t\r\n"',<>]`.
- The *scans* used `grep` (POSIX ERE, where `[[:space:]]` is fine), so detection
  was right while the matching rule was wrong. After a purge, verify token
  **fingerprints and lengths** (`sha256sum` of the matched token), never the
  count of a substring the replacement itself also contains.
- **`git rev-list --all` is not the publication surface, and neither is the
  force-push.** The surface is `refs/pull/*/head` on GitHub (see above): fetch it
  with `git fetch origin '+refs/pull/*/head:refs/prheads/*'`, `git grep` the
  identifiers and the live password *digests* over those refs (match the digest
  only — Compose doubles every `$`, so the escaped and unescaped spellings of one
  hash differ and a substring search for the `.env` value misses both), then
  `git update-ref -d` them again and `git gc --prune=now`, or the pre-rewrite
  objects sit in the local object database and come back in `rev-list --all`.

**The five open ⚠️ items do not block publication**, and none of them concerns
this repository's contents:

| # | Why it is not a publication blocker | Where the reader sees it |
|---|---|---|
| T3 / T4 | wildcard CORS on the Stremio streaming API plus `NO_CORS: 1` — a client-compatibility trade-off on a router that is already IP-allowlisted (`stremio-api-local-only`); no credential and no host is disclosed by the repo | `docker-compose.media.yml`, `docker-compose.proxy.yml` labels |
| H2 | floating image tags — a maintenance risk (silent upgrades), not a disclosure; the pinned subset is recorded in the finding | `docker-compose.*.yml` |
| U3 | the `192.168.0.0/16` allowlist is a decision every reader makes for their own LAN; the value lives in middleware labels, not in a secret | `docker-compose.proxy.yml` |
| U7 | the DNS fallback in `/etc/docker/daemon.json` is host state, not repository content | host config, documented in `AGENTS.md` |

They stay ⚠️ Open in the tables below so the posture is not overstated —
publishing changed none of them.

---

## Secrets & Credentials in Git

| # | Finding | Status | Notes |
|---|---------|--------|-------|
| S1 | `traefik/acme.json` (ACME private key + TLS private keys for all domains) | ✅ | Encrypted via `git-crypt` (`.gitattributes`) |
| S2 | `wireguard/wg0.conf` and `wireguard/wg0.json` (server + client private keys, preshared key) | ✅ | Encrypted via `git-crypt` (`wireguard/*`) |
| S3 | `windscribe.ovpn` (VPN config) | ✅ | Encrypted via `git-crypt` (`*.ovpn`) |
| S4 | `crowdsec/config/local_api_credentials.yaml` and `online_api_credentials.yaml` | ✅ | Encrypted via `git-crypt` (explicit entries in `.gitattributes`) |
| S5 | `.env` (all runtime secrets: DuckDNS token, WireGuard hash, Traefik basic auth, CrowdSec API key, etc.) | ✅ | Encrypted via `git-crypt` |

> **Note:** git-crypt protects secrets *in the remote repository*. Files remain plaintext on the working directory on disk. Host-level access still exposes all secrets.

---

## Container Isolation & Volume Mounts

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| C1 | **`portainer`** mounts `/var/run/docker.sock` directly — bypasses socket-proxy, grants full Docker (= root) API access | High | 🔵 Accepted | Portainer has no supported way to work through the read-limited socket-proxy, so the mount stays (accepted, like C3). Mitigated 2026-11-22: port 9000 is no longer published — the UI is the Traefik router `portainer` on `https://portainer.<DOMAIN>` with `portainer-local-only` (localhost/LAN/WireGuard/Docker), `auth`, `crowdsec`, `ratelimit`, `sec-headers`. Residual: anyone who can log in to Portainer is root-equivalent on this host — 2FA and a strong password are the remaining controls |
| C2 | **`doku`** previously mounted entire host `/` | High | ✅ Fixed | Now mounts only `/var/lib/docker` (read-only) — limits exposure to Docker data only |
| C3 | **`doku`** mounts `/var/run/docker.sock` directly | Medium | 🔵 Accepted | Read-only mount; doku is LAN-only (no Traefik labels). Could be routed via socket-proxy in future. |
| C4 | **`baobab-web`** mounted all of `/home/<user>/` read-only | Low | ✅ Fixed | Home is mounted **curated** instead: 12 data/cache trees (`Videos`, `Documents`, `Downloads`, `Pictures`, `Music`, `Public`, `Desktop`, `Calibre Library`, `snap`, `.cache`, `.vscode`, `.vscode-server`) → `/storage/home/*`, read-only. The credential trees (`.ssh`, `.gnupg`, `.pki`, `.docker`, `.config`, `.local` — keyrings live in `.local/share/keyrings`) and the shell history files stay outside the container, so a GUI-stack RCE no longer hands over SSH keys or API tokens. Still read-only, publishes no port, and is only reachable through Traefik (`baobab-local-only` ipallowlist + `auth` + `crowdsec` + `ratelimit-gui` + `sec-headers`). Residual: personal data in `Documents`/`Pictures`/…, incidental tool tokens that land in caches, and the repo's own plaintext configs |
| C5 | **`baobab-web`** re-enable checklist | — | ✅ Done | Enabled behind Traefik: router `baobab` on `${BAOBAB_DOMAIN}` (dedicated var, no `ports:` mapping), TLS via `letsencrypt`, middlewares `baobab-local-only,auth,crowdsec,ratelimit-gui,sec-headers` |

---

## Network Exposure

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| N1 | **Jackett** (9117) and **Stremio's streaming API** (11470) are published directly via `gluetun`, bypassing Traefik | High | ✅ Fixed | `firewall-docker-user.sh` hooks both ports (plus 3005/9090) into `HOMELAB-LAN-ONLY` in `DOCKER-USER`: sources outside `127.0.0.1/32,192.168.0.0/16,10.8.0.0/24` are `DROP`ped, so a router forward or a WAN client cannot reach them. Installed and enabled on the host 2026-11-23 (`homelab-docker-firewall.service`, `--status` reports the hooks). Residual: the four ports stay reachable from the whole LAN, and 9117/11470 bypass CrowdSec/`ratelimit`/`auth` because they do not go through Traefik |
| N2 | **`comet`** addon endpoint (Stremio torrent addon) | High | ✅ Fixed | Traefik `auth` removed: Stremio addon fetches cannot send HTTP basic auth, so it made the addon unusable. Comet now enforces `PUBLIC_API_TOKEN` as a path prefix (`/s/<token>/…`) plus `CONFIGURE_PAGE_PASSWORD` on `/configure`; Traefik still applies CrowdSec, rate limit and security headers. |
| N3 | **`wg-easy`** admin UI was published on port 51821 | Medium | ✅ Fixed | Port 51821 is no longer published: the UI is the Traefik router `wg` on `https://wg.<DOMAIN>` (`wg-local-only` allowlist + `auth` + `crowdsec` + `ratelimit` + `sec-headers`), so private-key exports sit behind an additional authentication layer. Only the tunnel (`51820/udp`) stays host-published — Traefik cannot proxy WireGuard |
| N4 | **AdGuard** setup wizard port 3001 was published | Medium | ✅ Fixed | Removed `3001:3000/tcp` from `docker-compose.home.yml`; temporarily restore only if the setup wizard is needed. |
| N5 | **Traefik dashboard** previously lacked an IP allowlist | Medium | ✅ Fixed | Added an IP allowlist for localhost, LAN, WireGuard, and Docker bridge source ranges in `docker-compose.proxy.yml`. |
| N6 | **`portainer`**, **`homepage`**, **`komga`**, **AdGuard** and **`wg-easy`** used host-published ports for their admin UIs | High | ✅ Fixed | Partially fixed (2026-11-22): Portainer (9000), Komga (8081), the AdGuard dashboard (3002) and wg-easy (51821) publish **no port** any more — they are Traefik routers on `portainer|komga|adguard|wg.<DOMAIN>` behind per-router `ipallowlist` + `crowdsec` (+ `auth` except Komga). Only `homepage` 3005 and `doku` 9090 stay host-published **by design** (no Traefik labels, LAN only); both are inside `HOMELAB-LAN-ONLY` since the 2026-11-23 install of `firewall-docker-user.sh` (`LAN_ONLY_TCP=(3005 9090 9117 11470)`), and both already sit on the `proxy` network, so containers could reach them by name anyway — the INPUT rules add no new container path |
| N7 | **Stremio Web UI** and **Stremio API** routers previously lacked auth | High | ✅ Fixed | Web UI keeps `auth` (`crowdsec,ratelimit,sec-headers,auth,stremio-headers`); the API router's `auth` made playback impossible → replaced by an IP allowlist, see N9 |
| N8 | **Nextcloud** previously had no network allowlist | High | ✅ Fixed | Added a Traefik IP allowlist for LAN and WireGuard clients in `docker-compose.nextcloud.yml`; access from outside those networks requires VPN. |
| N9 | **Stremio streaming API** (11470) sat behind HTTP basic auth — every playback, subtitle hash lookup and stats request failed with `401` | High | ✅ Fixed | Player requests (`<video>`/HLS, `/settings`, `/stats.json`, `/opensubHash`) cannot send basic auth. Removed `auth` from the `stremio-api` router and added `stremio-api-local-only` (`ipallowlist`: localhost, LAN, WireGuard, Docker ranges), keeping `crowdsec,ratelimit,sec-headers`. Remote viewing needs the VPN or an added source IP. |
| N10 | **Flat `proxy_network`** — every app, both Postgres instances, both Redis instances and the admin UIs shared one bridge network | High | ✅ Fixed | DB/Redis moved to `internal: true` networks; see N11 |
| N11 | **Immich / Nextcloud DB + Redis were reachable from any edge container** | High | ✅ Fixed | `immich-postgres`/`immich-redis` → `backend-immich`; `nextcloud-postgres`/`nextcloud-redis` → `backend-nextcloud` (both `internal: true`, no gateway). Only `immich-server`/`nextcloud-app` are also attached, over a second interface that keeps Traefik routing and outbound internet |
| N12 | **`comet`** — the only internet-facing service without a Traefik IP allowlist — sat on the flat edge network | High | ✅ Fixed | Moved to its own `comet-net`, shared only with `traefik` (routing) and `gluetun` (Jackett at `:9117`). It can no longer reach fava/baobab/immich/nextcloud, the admin UIs or either backend |
| N13 | **`immich-redis`** was unauthenticated | Medium | ✅ Fixed | Now runs `redis-server --requirepass ${REDIS_PASSWORD}`; `immich-server` receives `REDIS_PASSWORD` and the healthcheck authenticates. `nextcloud-redis` stays password-less on purpose: Nextcloud persists the password in `config.php` and the image only applies `REDIS_HOST_PASSWORD` on a first install, so enabling auth on the existing instance requires `occ config:system:set redis password`. Its isolation is the internal `backend-nextcloud` network |

| N14 | **`personal-site`** is the stack's first **public, unauthenticated** surface (`user.<STREAMING_DOMAIN>`, no `auth`, no IP allowlist) | Medium | 🔵 Accepted | A portfolio exists to be reachable from the internet, so the LAN-only chain every other router uses cannot apply. Compensating controls: Traefik `crowdsec` + `ratelimit` on the router, the contact API's own `5 requests / 10 min per IP` limiter with `trust proxy` limited to loopback/link-local/private ranges, Zod-validated input plus a honeypot field, `read_only` + `cap_drop: ALL` + `no-new-privileges` + no published ports on both tiers, and `personal-site-contact` on `personal-site-net` only (SMTP egress, no edge, no backend, no Traefik labels). Residual: the site content is public by definition, anyone can submit the form (bounded, not prevented), and the contact API is the only service here that parses untrusted request bodies |

> **Comet token caveat:** `/s/<token>` is a bearer secret carried in the URL, so it appears in
> `traefik/logs/access.log` and in Comet's request log (`docker logs comet`). Treat both as
> sensitive; to rotate, change `PUBLIC_API_TOKEN` in `.env`, restart, and re-install the addon
> from `https://<comet host>/configure` (the page injects the `/s/<token>` prefix automatically).

---

## Traefik Configuration

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| T1 | Log level was `DEBUG` — logs full request headers including auth tokens | Medium | ✅ Fixed | Changed to `WARN` in `docker-compose.proxy.yml` |
| T2 | `forwardedheaders.trustedips` covers all RFC1918 (`172.16.0.0/12`, `192.168.0.0/16`) — any LAN host or Docker container can forge `X-Forwarded-For` | Medium | ✅ Fixed | Narrowed to `127.0.0.1/32,172.16.0.0/12`. `192.168.0.0/16` was dropped: the 80/443 entrypoints use `mode: host`, so LAN clients connect directly and the real peer IP is preserved — trusting their XFF only allowed spoofing the `ipallowlist` middlewares. `172.16.0.0/12` stays because container→host calls (e.g. Stremio's `SERVER_URL`) are SNATed to the Docker bridge gateway. |
| T3 | `stremio-headers` middleware uses `accessControlAllowOriginList=*` (wildcard CORS) | Medium | ⚠️ Open | Scope to specific origins (e.g. `https://${STREMIO_DOMAIN}`) once streaming setup is stable |
| T4 | `NO_CORS: 1` in Stremio container disables CORS server-side | Medium | ⚠️ Open | Remove once `accessControlAllowOriginList` is properly scoped (T3) |
| T5 | **Stremio and Comet routers previously had no authentication** | High | ✅ Fixed | HTML/UI routers use the shared Basic Auth chain; the Stremio streaming API uses an IP allowlist because players cannot send basic auth (N9), and Comet uses `PUBLIC_API_TOKEN` (N2). Nextcloud uses its own login. |
| T6 | **GUI-over-VNC** (`baobab`) sat behind the shared `ratelimit` (`average=20`, `burst=50`) | High | ✅ Fixed | A noVNC page load fires ~65 ES-module requests inside one second and then opens `/websockify`; the shared bucket was already drained, so the WebSocket handshake was answered `429` and the UI never connected (the browser shows "failed to connect to server" on every reload — proven in `traefik/logs/access.log`: module GET burst at `11:58:24-25`, then `GET /websockify` `429`). The router now uses `ratelimit-gui` (`average=150`, `burst=300`, defined in `docker-compose.proxy.yml`) — the same control, sized for GUI asset bursts. |
| T7 | Test **`whoami`** service exposed a public router | Low | ✅ Fixed | Removed from `docker-compose.proxy.yml`; nothing referenced it |
| T8 | TLS 1.0/1.1 were still negotiable | Low | ✅ Fixed | `tls.options.default.minVersion: VersionTLS12` in `traefik/dynamic/tls.yml` (file provider, mounted read-only at `/etc/traefik/dynamic`) applies the `default` TLS options to every router (none override them). It cannot be a `--tls.options.*` CLI flag (Traefik v3's static decoder has no `tls` node; the container dies with "field not found, node: tls") nor a Docker label (the label decoder only accepts `traefik.tls.stores.default`) |
| T9 | `sec-headers` lacked HSTS subdomains, Referrer-Policy and Permissions-Policy | Low | ✅ Fixed | Added `stsIncludeSubdomains=true`, `referrerPolicy=no-referrer`, `permissionsPolicy=geolocation=(), microphone=(), camera=()` |

---

## Container Hardening

| # | Finding | Severity | Status | Recommendation |
|---|---------|----------|--------|----------------|
| H1 | **`price-fetcher`** ran as root inside `python:3.11-slim`, wrote to the financial data folder, then `chown`ed the file | Medium | ✅ Fixed | Now `user: "1000:1000"` with `HOME=/tmp/price-fetcher` and `pip install --user` (the image's `/root` is unreadable for uid 1000), invoking `pricehist` by absolute path; the `chown` step is gone because the process already writes as uid 1000. It can only touch what uid 1000 can |
| H2 | Several services still pull floating tags: `portainer/portainer-ce:latest`, `gotson/komga:latest`, `ghcr.io/flaresolverr/flaresolverr:latest`, `qmcgaw/gluetun:latest`, `ghcr.io/gethomepage/homepage:latest`, `amerkurev/doku:latest`, `g0ldyy/comet:latest`, `lscr.io/linuxserver/jackett:latest`, the untagged `adguard/adguardhome`, `linuxserver/duckdns`, `yegle/fava`, the floating `python:3.11-slim` base of `price-fetcher`/`markets` and Immich's `:release` | Low | ⚠️ Open | Pin to specific tags or SHA digests to prevent silent upgrades introducing regressions or CVEs. Pinned so far (2026-12-08): `traefik:v3.7.13`, `crowdsecurity/crowdsec:v1.8.1`, `tecnativa/docker-socket-proxy:v0.5.0`, `ghcr.io/wg-easy/wg-easy:14` (v15 removes every `WG_*` variable — read its migration guide before bumping), `ghcr.io/home-assistant/home-assistant:2026.12.2` (bumped 2026-12-11 for the orjson advisory; HA ships breaking changes monthly and supports no downgrade), `nextcloud:35-apache`, `postgres:16-alpine`, `redis:7-alpine`, `pgvector/pgvector:pg17`. `markets` adds no *new* scanned ref: it has only `build:` (so `audit/lib-images.sh` `derive_images` skips it) and its base image is already covered because `price-fetcher` names the same tag |
| H3 | `stremio-server` runs as root inside the container (volume mounted to `/root/.stremio-server`) | Low | 🔵 Accepted | Upstream image limitation; mitigated by VPN network isolation via `gluetun` |
| H4 | **No `.dockerignore`** — the `stremio` build context (`build: .`) was the whole repo, including the decrypted `.env`, data dirs and git-crypt blobs | Medium | ✅ Fixed | Added `.dockerignore` that denies the entire context (`*` + `!Dockerfile`). The Dockerfile only runs `apk`/`RUN` and never `COPY`s, so nothing is lost |
| H5 | **World-readable secrets on disk** — `wireguard/wg0.json`, `comet-data/comet.db*`, CrowdSec LAPI credentials, `stremio-data/httpsCert.json` and the bean ledgers were `0644`; `wireguard/` and `traefik/logs/` were `0755` | Medium | ✅ Fixed | `chmod 600` on the files and `chmod 700` on the two dirs; `start-homelab.sh` now preflights `wireguard/wg0.json`, `crowdsec/config/local_api_credentials.yaml` and `traefik/logs`. Residual: `komga/config/sessions.sqlite*` are `root:root 0644` and need `sudo chmod 600` |
| H6 | **`adguardhome`** ran as root and rewrote its git-crypt-tracked config through `renameio` (temp file + rename, mode `0600`), so every save left a **new** `root:root 0600` inode at `adguard/conf/AdGuardHome.yaml` and `git add` as uid 1000 failed with "Permission denied" | Medium | ✅ Fixed | Runs as `user: "1000:1000"` (same pattern as H1), so AdGuard's atomic rewrites stay user-owned and git-crypt/git keep working; `sysctls: net.ipv4.ip_unprivileged_port_start=0` (already Moby's default in a private netns) keeps `:53`/`:80` bindable, and the image's CMD already passes `--no-check-update`, so nothing rewrites the binary. `start-homelab.sh` refuses to start unless `adguard/conf` + `adguard/work` are uid-1000-owned **recursively** — a left-over root-owned config would make AdGuard abort while parsing it, i.e. no LAN DNS |
| H7 | **`homeassistant`** runs as **root** (the upstream image has no supported non-root mode: its `/config` is written by the Python process itself and several integrations shell out) | Medium | 🔵 Accepted | Shaped like H3 and bounded like it: no published port (`:8123` is reachable only through Traefik), `cap_drop: ALL` + `cap_add: NET_RAW` only, `no-new-privileges`, memory `1G`, no `privileged` and no `network_mode: host` (both of which upstream's example compose uses), and **no `init: true`** (the image's s6-overlay must own PID 1). What root can reach is the bind mount `${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}` — a dedicated state directory on the data drive, **outside the repo**, so no git-crypt-tracked file and no shell/credential directory is inside the container's writable path. Residual: a compromised HA integration can rewrite HA's own auth store (`/config/.storage/`), i.e. it owns the hub — accepted, since an integration already executes arbitrary Python *inside* the process |

---

## Audit & Vulnerability Scanning

### 2026-10-19 — Security Configuration Review

A configuration review was performed against the split Compose files. Results live in [`docs/archive/SECURITY_AUDIT.md`](docs/archive/SECURITY_AUDIT.md).

**What was fixed during this audit:**

| Finding | Change |
|---------|--------|
| AdGuard setup wizard was host-published | Removed the `3001:3000/tcp` mapping from `docker-compose.home.yml` |
| Traefik dashboard was missing an IP allowlist | Added a LAN/WireGuard allowlist in `docker-compose.proxy.yml` |
| Nextcloud was reachable from the public internet | Added a LAN/WireGuard allowlist in `docker-compose.nextcloud.yml` |
| LAN-only Docker-published ports had no repository firewall helper | Added `firewall-docker-user.sh`; it must still be installed and verified on the host |

**Still open:**
- Install the host firewall helper to restrict LAN-only published ports, including 9117/11470, 51821, 9000, and 3005.
- Scope Stremio's wildcard CORS configuration and revisit `NO_CORS` (T3/T4).
- Review Portainer's direct Docker socket mount (C1).

### 2026-11-22 — Hardening pass (Phase 0/1)

Applied without changing any access URL (no new subdomains required):

| Change | Detail |
|--------|--------|
| Comet isolated | Moved off `proxy_network` to `comet-net`, shared only with `traefik` + `gluetun` (N12) |
| DB/Redis isolated | Immich and Nextcloud Postgres/Redis now live on `internal: true` backends (N10/N11) |
| Redis auth | `immich-redis` requires `REDIS_PASSWORD`; `start-homelab.sh` refuses to start without it (N13) |
| Secret file modes | `chmod 600` on secrets, `chmod 700` on `wireguard/` + `traefik/logs/`; preflighted by `start-homelab.sh` (H5) |
| Build context | `.dockerignore` denies the whole `stremio` context (H4) |
| Traefik | `trustedips` narrowed (T2), TLS ≥ 1.2 (T8), extra security headers (T9), `whoami` removed (T7) |
| Nextcloud | `TRUSTED_PROXIES=172.16.0.0/12` so Traefik's `X-Forwarded-*` headers are honoured |

**Deliberately deferred:**

- **T3/T4 (CORS):** scoping `accessControlAllowOriginList` and removing `NO_CORS` can break video playback; needs a live playback test first.
- **`homepage` + socket-proxy:** `homepage/config/docker.yaml` exists, so the Docker widget is in use and `homepage` keeps `docker-socket`. The proxy still permits `GET` on the whole `/containers` API; a restricting proxy image is a later change.
- **Root-owned modes:** `komga/config/sessions.sqlite*` are `root:root 0644`; tighten with `sudo chmod 600`.

### 2026-11-22 — Hardening pass (Phase 2: admin UIs behind Traefik, non-root jobs)

| Change | Detail |
|--------|--------|
| Admin UIs routed, not published | `portainer` (was 9000), `komga` (was 8081), the AdGuard dashboard (was 3002) and the wg-easy UI (was 51821) publish **no host port** any more: each is a Traefik router on `portainer\|komga\|adguard\|wg.<ADMIN_DOMAIN>` (see the hostname row below), TLS via `letsencrypt`, inside a per-router `ipallowlist` (localhost, LAN, WireGuard, Docker) with `crowdsec` + `ratelimit` + `sec-headers` (N3/N6) |
| No new secrets or `.env` entries | Hostnames derive from `${ADMIN_DOMAIN:-${STREAMING_DOMAIN}}` — `ADMIN_DOMAIN` is an optional override with a nested default, so nothing had to be added to `.env`, DuckDNS or the certificates. The first attempt used `<name>.${DOMAIN}` and had to be reverted, see the follow-up row |
| Where `auth` sits | `portainer`, `adguard` and `wg` keep the shared basic `auth` on top of their own logins (browser-only surfaces; Portainer is root-equivalent, wg-easy hands out client private keys). `komga` deliberately has **none** — OPDS/mobile reader clients cannot send HTTP basic auth, so its own login plus the allowlist are the controls (same rule as Nextcloud) |
| `price-fetcher` non-root | `user: "1000:1000"`, `HOME=/tmp/price-fetcher`, `pip install --user`, absolute-path invocation, `chown` step removed (H1) |
| `adguardhome` non-root (permanent fix) | `user: "1000:1000"` + pinned `net.ipv4.ip_unprivileged_port_start=0`: AdGuard saves through `renameio` (temp file + rename, mode `0600`), so as root each save replaced the git-crypt-tracked config with a **new root-owned inode** and `git add` failed as uid 1000. Hand-`chown`ing could not hold (the next save undid it) and a directory default ACL cannot help (the requested `0600` zeroes the ACL mask). `start-homelab.sh` now preflights recursive uid-1000 ownership of `adguard/conf`/`adguard/work`, and `tests/status` asserts the container user (H6) |
| Firewall + audits synced | `firewall-docker-user.sh` `LAN_ONLY_TCP=(3005 9090 9117 11470)`; `audit/scan-internal-ports.sh` now asserts 3001/3002/8080/8081/9000/51821 are **closed**, probing with `nc` (the old `curl … \|\| echo ERR` yielded `000ERR` and reported closed ports as open); `tests/status` gained `check_port_closed`, `check_routed_through_traefik` and `check_no_published_ports` |
| Verified live (2026-11-22 22:15) | Host listeners are only `22, 53, 80, 443, 3005, 9090, 9117, 11470` — 3002/8081/9000/51821 are gone. `openssl s_client` shows Let's Encrypt SANs for `adguard.`/`komga.<DOMAIN>` (issued 20:07 UTC, 90-day). From the LAN, with certificates validated (no `-k`): `komga.` → `200`, `portainer.`/`adguard.`/`wg.` → `401`. The same names fetched through public DNS answer `403` **by design** (hairpin NAT makes a LAN client look WAN-sourced, so the allowlist rejects it), which is why `tests/status` now asserts routers with `check_router` (`curl --resolve` to `192.168.1.100`) instead of trusting DNS. `audit/scan-internal-ports.sh`: 13 pass / 2 warn / **0 fail** |
| Dual-homed routing fix | `nextcloud-app` and `immich-server` gained `traefik.docker.network=proxy_network`. Without it the Docker provider sometimes picked the `backend-*` address, which Docker's isolation chains silently DROP: `<DOMAIN>/nextcloud` then hung for Traefik's 30 s dial timeout and returned `504`, while the same request straight to the container answered in 20 ms (access log: backend `http://172.18.0.4:80`, `30001ms`) |
| Admin-UI hostnames moved (follow-up, 22:35) | Those `401`/`200` results were measured with `curl --resolve`, which pins the name to the LAN IP — a browser cannot do that. In real browsing all four answered **`403`**: AdGuard rewrites only `*.<STREAMING_DOMAIN>` (plus the bare `<DOMAIN>` apex), so `<name>.<DOMAIN>` resolved to the WAN IP `203.0.113.10` from the LAN, hairpinned, and the `ipallowlist` rejected the WAN-sourced request. The routers are now `adguard\|komga\|portainer\|wg.<ADMIN_DOMAIN>` = `…example.duckdns.org`, which the wildcard rewrite maps to `192.168.1.100` (verified with `dig @192.168.1.100`, old names still answering the WAN IP); each name gets its own Let's Encrypt cert from the same resolver. `nextcloud`/`dashboard` stay on the `<DOMAIN>` apex because `stremio-api` claims every path of the `<STREAMING_DOMAIN>` apex |

### 2026-11-23 — WireGuard remote access: UFW INPUT gap (container → host)

A phone on 5G could not open any service through the tunnel ("site can't be
reached"), while `wg show` reported a healthy handshake and AdGuard's rewrite
and the Traefik routers were all correct. Root cause was on the host firewall,
not in Compose:

| Change | Detail |
|--------|--------|
| Root cause | `wg-easy` (`172.22.0.6`) forwards the client's DNS to AdGuard (`192.168.1.100:53`) and its HTTPS to Traefik. Those packets arrive on the **same bridge** as their DNAT rule, so Docker's `-A DOCKER -i br-… -j RETURN` skips the DNAT, the packet is delivered locally and it is filtered by UFW's INPUT chain — which is `DEFAULT_INPUT_POLICY=DROP`. `[UFW BLOCK] IN=br-8f57… SRC=172.22.0.6 DST=192.168.1.100 PROTO=UDP DPT=53` at 21:20 (right after a client was created) and **zero** requests from `172.22.0.6` in `traefik/logs/access.log`. `firewall-docker-user.sh` had the right intent but applied it in `DOCKER-USER` (FORWARD), which this traffic never traverses |
| Fix | `firewall-docker-user.sh` gained "PART 2": `ufw allow from 172.16.0.0/12 to <host ip>` for `53 tcp/udp`, `80/443` and `LAN_ONLY_TCP` (`3005 9090 9117 11470`). Applied via `ufw`, not raw iptables, because `ufw reload` rebuilds INPUT while `ufw allow` persists in `/etc/ufw/user.rules`. `--status` reports each rule as present/missing |
| Side effect fixed | `/etc/docker/daemon.json` sets `dns: ["192.168.1.100","1.1.1.1"]`, so every container on the proxy bridge lost the same lookup and silently fell back to `1.1.1.1`, bypassing AdGuard filtering. 2478 `UFW BLOCK … DPT=53` lines from `172.18/172.22` addresses; the `172.22.0.x` ones were recurring |
| Expected behaviour kept | A phone **without** the VPN still gets `403`: the LAN-only hostnames resolve to the WAN IP (`203.0.113.10`), hairpin, and the `*-local-only` allowlists reject WAN-sourced requests. With the tunnel the request arrives as `172.22.0.6`, which the allowlists already trust — no allowlist change was needed |
| Residual | Every WireGuard client is masqueraded to the same source address, so Traefik/CrowdSec see one IP for all of them (shared `ratelimit` bucket, per-IP bans apply to the whole tunnel). Accepted: the tunnel is a trusted LAN segment |

**Still open after this fix:** T3/T4 (CORS — needs a playback test), C1 (Portainer's socket mount — accepted), H2 (`:latest` tags), the `homepage` socket-proxy image, `komga/config/sessions.sqlite*` modes.

### 2026-11-23 — WireGuard & host-firewall security review

Read-only review of the tunnel path and both firewall layers, right after the
INPUT fix landed. **Verified live:** the unit is `enabled`/`active`, all 8
`172.16.0.0/12 → 192.168.1.100` INPUT rules are both running
(`iptables -S ufw-user-input`) and saved (`ufw show added`), and the access log
shows authenticated tunnel traffic (fava as the test user, a Nextcloud client
sync) arriving 8 minutes after the install — where the same path had produced
zero requests before. Only 9 `UFW BLOCK` lines since the install, of which the
Docker-sourced ones are the two `172.22.0.3:53` of the apply race itself
(`21:37:03`); everything else is a LAN host probing `7680` and internet QUIC
scanners hitting `443/udp`. Host listeners are exactly `22, 53/tcp+udp, 80, 443,
3005, 9090, 9117, 11470, 51820/udp` (plus mDNS `5353` and localhost-only CUPS
`631`) — no leftover 3001/3002/8081/9000/51821.

| # | Finding | Severity | Status | Notes / recommendation |
|---|---------|----------|--------|------------------------|
| W1 | **`wg-easy` kept `SYS_MODULE`** next to `NET_ADMIN` | Medium | ✅ Fixed & verified live | `wireguard` is a loadable module that is already loaded, and creating a `wireguard` link makes the kernel's own `rtnl-link-wireguard` autoload it. Checked against the real v14 source (`src/lib/WireGuard.js`): the container only runs `wg-quick down/up wg0`, `wg syncconf` and `wg` — **no `modprobe` anywhere** — and it does not even mount `/lib/modules`, so `SYS_MODULE` could never have loaded a driver from inside. Dropped 2026‑11‑23. Verify with `docker ps` (`(healthy)`), `docker exec wg-easy ip -4 addr show wg0` (`10.8.0.1/24`) and a phone that reconnects and loads a page. **v15's reference compose puts `SYS_MODULE` + a `/lib/modules` mount back**, so the W2 pin is also what stops a silent upgrade from re-adding this |
| W2 | `wg-easy` floated on `:latest` with default caps and no `no-new-privileges` | Low | ✅ Fixed & verified live | Pinned to `ghcr.io/wg-easy/wg-easy:14`. Measured on ghcr: `latest` and `14` are the **same digest** (`sha256:5f26407f…`) while `15`/`15.5.0` are `sha256:071f79a6…`, so the pin changes no bytes today and only removes drift — v15 deletes every `WG_*` variable in favour of a setup wizard, expects `/lib/modules`, and changes the on-disk state format. Hardening added: `cap_drop: ALL` + `cap_add: [NET_ADMIN, NET_RAW, DAC_OVERRIDE]`, `security_opt: no-new-privileges`. `DAC_OVERRIDE` is **required**, not sloppiness: `./wireguard` is `uid 1000`-owned `0700` and wg-easy rewrites `wg0.conf`/`wg0.json` in place with `fs.writeFile` (which keeps the existing owner/mode), so a container root without it cannot even traverse the directory. `NET_RAW` is required too, and this one was found the hard way: the image's `iptables` is `/etc/alternatives/iptables -> iptables-legacy`, xtables-legacy sends its table queries over an `AF_INET SOCK_RAW` socket, and the kernel answers `EPERM` from `socket()` — reported as `can't initialize iptables table 'nat': Permission denied (you must be root)` despite `CapEff=NET_ADMIN`. `wg-quick up` then deleted `wg0` and the container crash-looped (2026‑11‑23 21:17, `Restarting (1)`), which also removed the Traefik router (`wg.${ADMIN_DOMAIN}` answered `404` instead of `401`). Measured cap matrix: `--privileged` ✅, `NET_ADMIN` + `NET_RAW` ✅, `NET_ADMIN` alone ❌, `NET_ADMIN` + `SYS_ADMIN` ❌ — so nothing beyond `NET_RAW` is needed (`iptables-nft`, which uses netlink, would work with `NET_ADMIN` alone, but the image's alternatives choose legacy and the image must not be patched at runtime). Correction to this row's first version: the image **already ships a `HEALTHCHECK`** (`wg show \| grep -q interface`, v14 Dockerfile) — only its `--interval`/`--timeout` flags sit after the CMD and are therefore ignored (Docker's 30 s defaults apply). So `(unhealthy)` is a true signal that `wg0` is down, not noise |
| W3 | **Every tunnel client is masqueraded to one address**, so Traefik/CrowdSec cannot tell clients apart | Low | 🔵 Accepted | One `ratelimit` bucket and one CrowdSec decision for the whole tunnel; a ban locks out all clients. The tunnel is treated as a trusted LAN segment (same trust as `192.168.0.0/16`), and clients can reach each other's `10.8.0.x` and the whole LAN by design. A stolen/unrevoked device is therefore full LAN membership — revoke lost devices in the wg-easy UI (it removes the peer from `wg0.conf`) |
| W4 | Tunnel clients have a **single DNS resolver** (`WG_DEFAULT_DNS` = AdGuard on `192.168.1.100`) | Low | 🔵 Accepted | If AdGuard is down or restarting, every tunnel client loses name resolution outright (no fallback, unlike containers which get `1.1.1.1` from `daemon.json`). Acceptable for a LAN-access VPN; add a second resolver (`WG_DEFAULT_DNS=192.168.1.100,9.9.9.9`) if that matters |
| W5 | Private keys on disk: `wireguard/` is `0700`, `wg0.conf`/`wg0.json` are `0600`, both matched by `wireguard/* filter=git-crypt` | — | ✅ OK | Holds after wg-easy rewrote them (2026‑11‑23 22:19, the recreate that applied the new cap set). Note the repo is **unlocked** on this host (`.env`, `acme.json`, `AdGuardHome.yaml` are plaintext in the worktree), so the clean/smudge filters are what keep a commit encrypted — check `git diff --cached --numstat` shows `- -` (binary) for the two files. Any file wg-easy writes stays flat inside `wireguard/`, so it inherits the attribute (a v15 SQLite DB would too) |
| U1 | INPUT policy is `DROP` + `FORWARD` `DROP`, `IPV6=yes`, and the 8 new `ufw allow` rules are the **only** INPUT exception for Docker sources | — | ✅ OK | `ufw` is `ENABLED=yes`, `LOGLEVEL=low` (blocks are logged; `/var/log/ufw.log` is `syslog:adm 0640`, readable by `adm`). `51820/udp` deliberately has **no** INPUT rule: Docker DNATs it, so it is FORWARD traffic — do not "fix" that by adding a ufw rule |
| U2 | The INPUT rules are **wider than the tunnel**: any container in `172.16.0.0/12` may reach `homepage:3005`, `doku:9090`, `jackett:9117`, `stremio:11470` on the host address | Low | 🔵 Accepted | Not a new path for `proxy_network` (`homepage`/`doku` live there and are reachable by name) and `backend-*` networks are `internal: true` with no route to the host; the one genuinely new reach is `comet` (comet-net only) → `:3005`/`:9090`, both unauthenticated but already LAN-open. Narrowing would mean pinning `wg-easy` to a fixed IP and allowing only that `/32` |
| U3 | `HOMELAB_ALLOWED_NETS` trusts the whole `192.168.0.0/16` | Low | ⚠️ Decide | Every host on every `192.168.x` segment can reach the four LAN-only ports directly (no Traefik allowlist, no auth on `homepage`/`doku`). If a guest/IoT Wi-Fi sits on another `192.168.*` subnet, set `HOMELAB_ALLOWED_NETS="127.0.0.1/32 192.168.1.0/24 10.8.0.0/24"` and re-run `sudo ./scripts/firewall-docker-user.sh --install-system` |
| U4 | `DOCKER-USER` rules are **IPv4-only** (`iptables`, no `ip6tables` twin) while `ufw` runs `IPV6=yes` with an empty `user6.rules` | Info | 🔵 Accepted | The host has **no global IPv6 address**, so the `[::]` listeners on 3005/9090/9117/11470/51820 are link-local and v6 INPUT is default-deny either way. Revisit if Docker IPv6 or ISP IPv6 is enabled — the IPv4 hooks would not apply |
| U5 | `homelab-docker-firewall.service` ran `ExecStart=…/firewall-docker-user.sh` **as root** out of a user-writable tree, and re-detected `HOST_IP` on every boot | Medium | ✅ Deployed & verified live | Any process running as the checkout owner could edit a root-executed file and wait for the next boot or `systemctl restart`; `HOST_IP` was also re-detected from the default route each boot, so a slow/odd network made the oneshot exit 1 and the host then ran with **no** `DOCKER-USER` hooks and no INPUT rules. Fix is now built into the script: `sudo ./scripts/firewall-docker-user.sh --install-system` deploys a copy to `/usr/local/sbin/homelab-firewall` (`root:root 0755`, in a root-owned directory), writes the unit with `ExecStart` pointing at **that** copy, `Wants=/After=network-online.target`, `Environment=HOMELAB_HOST_IP=192.168.1.100`, then `daemon-reload` + `enable` + `restart` (restart, because an active oneshot keeps its old `ExecStart`). `--install` still writes the repo path and now prints the escalation warning; `--remove` deletes the deployed copy too. `--status` gained a unit section that reports owner/mode of the executed file, flags group/world-writable or non-root, compares the deployed copy against its `# deployed-from:` source, and warns when the pinned address no longer matches the host — so drift is visible instead of silent. Note the repo copy keeps `0775` on purpose: it is what you edit, and only the deployed copy must be immutable to the unprivileged checkout owner. No container can reach either file (mounts are subdirectories, never the repo root), so the attack path is host-side only. **Deployed and verified live 2026‑11‑23 22:19:** unit `enabled`/`active` with `ExecStart=/usr/local/sbin/homelab-firewall` (`root:root 0755`), the deployed copy `cmp`-identical to the repo script, pinned `HOMELAB_HOST_IP=192.168.1.100` matching the host, 8/8 INPUT rules in `ufw-user-input` **and** in `ufw show added`, 6 `DOCKER-USER` hooks |
| U6 | The `*-local-only` allowlists only work because they contain `172.16.0.0/12`; their `10.8.0.0/24` entries are inert for HTTP | Info | ✅ OK | A tunnel request reaches Traefik as a **Docker bridge address** (`172.21.0.1`, the `br-f79dc8f929a2` gateway, in the 2026‑11‑23 test) — not `10.8.0.x`, and not the `172.22.0.6` that the DNS path uses. Never narrow an allowlist to `10.8.0.0/24` alone "because WireGuard": that would lock the tunnel out |
| U7 | `/etc/docker/daemon.json` keeps `dns: ["192.168.1.100","1.1.1.1"]` | Low | ⚠️ Open (optional) | The primary works now (that is what the INPUT rules fixed), but the fallback still bypasses AdGuard filtering whenever it fires, for every container. Consider a filtering fallback (`1.1.1.2` or `9.9.9.9`). The file sets nothing else — no `no-new-privileges`, no `userland-proxy: false`, no `live-restore` |

**Priority order:** W1 (drop `SYS_MODULE`) → U5 (root-owned copy of the firewall
script + pinned host IP) → W2 (pin the wg-easy tag before v15 reaches `latest`)
→ U3 (decide on `192.168.0.0/16`) → U7. Everything else is accepted or
informational.

**State after the 2026‑11‑23 fixes — both live:** W1, W2 and U5 are in the repo
(`docker-compose.vpn.yml`: pinned `:14`, `cap_drop: ALL`, `no-new-privileges`;
`firewall-docker-user.sh`: `--install-system`) **and deployed** on
2026‑11‑23 22:19. The container was recreated **from the merged stack**
(`./scripts/start-homelab.sh`, or the full 8‑file `docker compose … up -d wg-easy`) —
never `-f docker-compose.vpn.yml` alone, because `proxy` is declared as
`name: proxy_network` in `docker-compose.base.yml`, so a single-file project
would create a second `homelab_proxy` bridge and detach wg-easy from Traefik
*and* from its `172.22.0.6` address; `./wireguard` is a bind mount, so peers
survive the recreate. Live result: `wg-easy` `Up (healthy)`, `restarts=0`,
`wg0` = `10.8.0.1/24` UP, zero `Permission denied` in the logs,
`wg.${ADMIN_DOMAIN}` back to `401` (it had answered `404` while the container
crash-looped), `tests/status/test_wireguard.sh` 22 passed / 0 failed /
0 skipped, and the unit reports `enabled`/`active` with
`ExecStart=/usr/local/sbin/homelab-firewall` (`root:root 0755`), `cmp` identical
to the repo copy, pinned `HOMELAB_HOST_IP=192.168.1.100` matched, 8/8 INPUT
rules present in `ufw-user-input` and in `ufw show added`, 6 `DOCKER-USER`
hooks. **Still unproven:** end-to-end client traffic through the `PostUp` NAT
rule — `wg show wg0 latest-handshakes` had no handshake since the recreate
until a phone reconnects (5G, tunnel up) and loads a page. Rollback for the cap
change is deleting the `cap_drop:` block and adding `SYS_MODULE` back; the
tunnel itself only needs `NET_ADMIN` + `NET_RAW` (legacy iptables raw socket) +
`DAC_OVERRIDE`.

### 2026-11-23 — `markets` dashboard (new service)

A new service, added with its controls in place — no finding to fix, recorded
here so the posture is stated rather than implied by the compose file.

| Control | Detail |
|--------|--------|
| No published port | The only way in is the Traefik router `markets` on `https://markets.${STREAMING_DOMAIN}` (labels-only; AdGuard rewrites `*.<STREAMING_DOMAIN>`). The container publishes nothing and `tests/status` asserts that with `check_no_published_ports` |
| Middleware chain | `markets-local-only,auth,crowdsec,ratelimit,sec-headers`: the same chain as `fava` — browser-only surface, so `auth` stays. It also carries the app's own CSP (`script-src 'self'`, `frame-ancestors 'none'`) |
| Unprivileged uid | Image and compose both pin `10001:10001` (`groupadd`/`useradd` in `markets/Dockerfile`, no shell login). Two bind mounts: the chart-history state directory (`MARKETS_STATE_DIR`, see the recorded-history row), owned by that uid and preflighted by `./scripts/start-homelab.sh`, and — since 2026-12-08 — the **single** generated file `./bean_folder/prices.bean` at `/ledger/prices.bean:ro` (the funds' daily NAV series, see the ledger row). Deliberately not the whole `bean_folder`: that directory holds the personal ledger, which this service has no reason to read |
| Immutable root filesystem | `read_only: true`; the writable paths are the tmpfs `/tmp/markets-cache` (`size=16m`, `nosuid,nodev,mode=0700`) for upstream responses and the state bind mount `/state` for the recorded chart history. `tests/status` asserts both the flag and the tmpfs |
| Fund ledger (read-only) | `bean_folder/prices.bean` is mounted read-only at `/ledger/prices.bean` (`MARKETS_LEDGER_FILE`) and only its `price` directives are parsed into chart points. It is *public market data* the stack already generates (`price-fetcher` writes it from Yahoo), not user data, and the mount is a single file rather than the directory so a parser bug or a compromised image cannot read `accounts.bean`/`main.bean`. `read_only: true` plus `cap_drop: ALL` means nothing can be written back |
| Recorded chart history | Onvista closed its chart endpoint to anonymous callers (2026-12-04), so the service records the price samples from its own quote polls into `/state/history/<id>.jsonl` (outside the repo, on the data drive, `${MARKETS_STATE_DIR:-/mnt/disk1/markets}`, uid 10001). Nothing but numbers is stored — no request, no credential, no upstream body — and an instrument id must match `ID_RE` before it becomes a filename, so the path cannot escape the directory. Recording off is the safe failure: `history.writable=false` in `/api/healthz` and the charts fall back to whatever the upstream series still delivers |
| Daily series backfill (HTTP egress) | The six non-ledger instruments get five years of daily closes from `query1.finance.yahoo.com` (`v8/finance/chart/<ticker>?range=5y&interval=1d`, tickers from `instruments.json`), because Onvista's chart endpoint is closed to anonymous callers (`AGENTS.md`). It is an outbound *read* of public market data: no credential, no cookie, no query string that carries anything about this deployment (the only variable part is a ticker from a strict `DAILY_SYMBOL_RE`), and the response is parsed into `[epoch_ms, price]` pairs and stored as `<state>/history/<id>.daily.json` — numbers and the source stamp only, nothing echoed back. Its gate scope is `daily`, its knobs are `MARKETS_DAILY_ENABLED`/`MARKETS_DAILY_TTL`, and a throttled or unreachable day keeps the last stored file instead of clearing anything |
| Capabilities | `cap_drop: ALL` + `security_opt: no-new-privileges=true`; the service binds `:8080` and needs no capability |
| Resource limit | `deploy.resources.limits.memory: 192M` |
| No new secrets | Both upstreams (Onvista and Yahoo Finance) are keyless, so nothing was added to `.env`: `MARKETS_DOMAIN` is an optional override with a nested default, and the service needs no database, token or credential |
| Attack surface in the image | `pip` is never invoked (stdlib only, `server.py` + `instruments.json` + `static/`), `python:3.11-slim` is the base, the healthcheck is a stdlib `urllib` probe, and `markets/.dockerignore` keeps the build context to the service directory |
| Vendored asset provenance | `static/vendor/chart.umd.min.js` is Chart.js **4.6.2** upstream (`sha256:3f288f4f26882c26b58931fb586a9b4f30370b5de38d69dc005b0bd05b08e113`), served same-origin under `script-src 'self'` — no CDN, so no SRI indirection and any swap shows up in the diff |

#### Review findings

| ID | Finding | Severity | Status | Detail |
|----|---------|----------|--------|--------|
| M1 | **Keep-alive request desync:** a request with a body was answered without the body being read, so the bytes were parsed as the next request on the same socket | Medium | ✅ Resolved | Reproduced before the fix (2026‑11‑23): one `POST /api/dashboard` with `Content-Length` returned `405` **and then served the smuggled `GET /api/healthz`** in its body. Nothing here accepts a body, so `_drop_body()` now sets `close_connection` for any `Content-Length != 0` / `Transfer-Encoding` and `_common_headers` advertises `Connection: close`; draining was rejected because the length is attacker-controlled. `markets/tests/test_server.py` pins it with 6 raw-socket checks (POST and GET: one response, smuggled request not served, `Connection: close`), and body-less pipelining still works. Traefik is the only reachable peer, so the exposed half was the desync of a *pooled* backend connection rather than a direct attack — still fixed before deploy |
| M2 | `GET /api/dashboard?refresh=1` forces upstream fetches, bypassing the per-record TTLs | Low | 🔵 Accepted | The dashboard has a refresh button and the flag is the honest way to express "fetch now". Amplification is bounded on three sides: `markets-local-only` + `auth` in front, Traefik `ratelimit` (`average=20`, `burst=50`), and the process-wide `UPSTREAM_MIN_INTERVAL` rate limiter plus the fixed 10-instrument fan-out with a `REQUEST_DEADLINE` |
| M3 | Third-party chart bundle vendored without a recorded checksum | Low | ✅ Resolved | Recorded in the row above (version + `sha256`); the bundle is committed, so a substitution is visible in review rather than inherited silently from a CDN |

**Residual risk:** the dashboard renders third-party market data, so it is a
read-only view — there is no write path, no upload and no user input beyond the
range key, which is validated against a fixed `RANGES` map (`unknown range → 400`,
asserted by `tests/status/test_markets.sh`), plus the `refresh` boolean behind
M2. Upstream responses are size-capped and parsed before caching, and no request
body is ever read (M1).

### 2026-11-28 — `homeassistant` (new service)

A new service, added with its controls in place. The only numbered finding is
**H7** (the image runs as root); everything else is recorded here so the posture
is stated rather than implied by the compose file.

| Control | Detail |
|--------|--------|
| No published port | The only entry point is the Traefik router `homeassistant` on `https://homeassistant.<STREAMING_DOMAIN>` (labels-only; AdGuard already rewrites `*.<STREAMING_DOMAIN>` to the host). Nothing is published on the host and `tests/status/test_homeassistant.sh` asserts that with `check_no_published_ports` |
| Middleware chain | `homeassistant-local-only,crowdsec,ratelimit-gui,sec-headers` — an IP allowlist (localhost, LAN, WireGuard, Docker), CrowdSec, a GUI-sized bucket and the shared headers. Deliberately **no `auth`**: the iOS/Android companion apps cannot answer a basic-auth challenge, so `auth` breaks the app while a browser keeps working (the N2/N9 rule). HA's own login (`/config/.storage/auth`) is the authentication layer, and only allowlisted networks ever reach it |
| `ratelimit-gui`, not `ratelimit` | A cold frontend fetches dozens of JS chunks in one burst and then upgrades `/api/websocket`; the shared bucket (`average=20`) would answer the handshake `429`, which is the exact failure recorded in T6 for baobab's noVNC. `ratelimit-gui` is `average=150`/`burst=300`, and the test asserts the WebSocket answers `101` |
| Capabilities | `cap_drop: ALL` + `cap_add: NET_RAW` only — ICMP-based integrations (ping/device trackers, DHCP discovery) open raw sockets and fail with `EPERM` without it. `bootproto`/`sys_admin`/`net_admin` are **not** granted, and the container is not `privileged` |
| No host networking | `networks: [proxy]` only (no `network_mode`), so the only way in is Traefik and the container cannot bind host ports or sniff the LAN. Upstream's compose example uses `network_mode: host` + `privileged: true`; that is rejected here |
| `no-new-privileges` (and **no** `init: true`) | setuid binaries cannot escalate. `init: true` is deliberately absent: the image is s6-overlay based and its PID-1 shim aborts with `s6-overlay-suexec: fatal: can only run as pid 1` (exit 100, endless restarts) when docker-init owns PID 1 — verified 2026-11-28; s6 already supervises the processes it starts. `tests/status/test_homeassistant.sh` asserts both halves so `init:` cannot be "fixed" back in |
| Resource limit | `deploy.resources.limits.memory: 1G` |
| State outside the repo | `${HOMEASSISTANT_CONFIG_DIR:-/mnt/disk1/homeassistant}` → `/config` holds `configuration.yaml`, `.storage/` (owner account, refresh/long-lived tokens), the recorder SQLite DB and `custom_components/`. It must stay outside the checkout: the process is root, so an in-repo directory would be root-owned (the H6 failure mode) *and* would put an auth store on an unencrypted git path. `start-homelab.sh` preflights it; the test fails if the variable ever points inside the repo |
| Pinned image | `ghcr.io/home-assistant/home-assistant:2026.12.2` — the release `stable` resolved to on 2026-12-11 (index digest `sha256:03c0f60f…`), bumped from `2026.11.3` because 2026.12.2 replaces orjson with `meteorjson` after Trail of Bits' 2026-12-10 disclosure (HA alerts id `orjson`; every Core release up to and including 2026.12.1 is affected, and the `homeassistant_alerts` integration surfaces it as the repair `orjson.markdown_homeassistant`). Pinned rather than floating because HA ships breaking changes every month and offers no downgrade path, so bumps are deliberate — this one went in immediately because it was a critical advisory rather than a feature release (H2 covers the remaining `:latest` tags) |
| No new secrets | No token, DB or key was added to `.env`; the owner account is created in the HA UI on first boot and stored in `/config/.storage/` |
| Known `sec-headers` interactions | `permissionsPolicy` (T9) drops geolocation/microphone/camera — browser Assist voice input therefore does not work — and `frameDeny` blocks embedding dashboards in iframes. Both are documented trade-offs, not regressions |
| Reverse-proxy config | `use_x_forwarded_for: true` + `trusted_proxies: [172.16.0.0/12]` in the **stable** slot of `/config/.storage/http` (HA 2026.11 ignores the `http:` YAML block after a one-time import, and a staged config is a 5-minute trial). Without it HA answers every proxied request `400`, so `./scripts/start-homelab.sh` writes it and `tests/status/test_homeassistant.sh` asserts it; it also makes HA log the real client address instead of Traefik's bridge address. `devices:`/`group_add` only if a Zigbee/Z-Wave stick is ever attached |

**Residual risk:** HA is the hub, so a malicious or compromised integration
already runs arbitrary Python inside the service that holds the automations and
can unlock/arm whatever it controls. The controls above bound *reach* (LAN-only,
no host network, no ports, no privileges), not *behaviour*; the only real answer to
behaviour is keeping `custom_components/` to vetted sources and bumping the pin
deliberately.

### 2026-12-07 — `personal-site` (new service, first public surface)

The portfolio and its contact form were migrated into the stack from a standalone
project (`./personal-site`). Recorded here because it is the first router in this
repo that is **deliberately reachable by anyone** — the only numbered finding is
**N14**; everything else is stated rather than implied by the compose file.

| Control | Detail |
|--------|--------|
| No published port | Both containers publish nothing; the only entry point is the Traefik router `personal-site` on `https://user.<STREAMING_DOMAIN>` (labels-only; AdGuard rewrites `*.<STREAMING_DOMAIN>` for the LAN, DuckDNS answers it from the WAN). `tests/status/test_personal_site.sh` asserts it with `check_no_published_ports` |
| Middleware chain | `crowdsec,ratelimit` — **no `auth`, no `*-local-only`**. A public portfolio behind basic auth is a 401, not a portfolio, and the no-JS form post/crawlers cannot authenticate. `crowdsec` is the only reputation control in front of it, which is why the API also rate-limits on its own (N14) |
| No `sec-headers` | Adding it would *weaken* this site: the Caddyfile already sends `Strict-Transport-Security`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin`, `Cross-Origin-Opener-Policy` and a blocking `Permissions-Policy`, while the shared middleware sets `referrerPolicy=no-referrer` (T9) and a generic header set. The test pins the Caddy values, so a later "consistency" edit fails |
| Unprivileged uid | `personal-site-web` runs as `caddy` (uid `10001`, `USER caddy`), `personal-site-contact` as `node` (uid `1000`, `USER node`). Neither owns a host path: there are no bind mounts at all, and the only writable path is `/tmp` |
| Immutable root filesystem | `read_only: true` on both, with a `tmpfs` at `/tmp` (`16m`/`8m`) as the single writable location. Caddy's `XDG_CONFIG_HOME`/`XDG_DATA_HOME`/`HOME` point into that tmpfs so it never needs to write to the image layers |
| Capabilities | `cap_drop: ALL` + `security_opt: no-new-privileges=true` on both. `:8080`/`:3000` are unprivileged ports, so no capability is needed |
| Resource limits | `256M` (web) / `192M` (contact) |
| Network segmentation | `personal-site-contact` is on `personal-site-net` **only** — it can reach the SMTP host and nothing else in the stack (no Traefik, no admin UIs, no `backend-*`, no `proxy_network`). `personal-site-web` is dual-homed (`proxy_network` + `personal-site-net`) and carries `traefik.docker.network=proxy_network`, without which Traefik dials a `personal-site-net` IP whose isolation chain DROPs the SYNs (30 s timeout → `504`) |
| Input handling | The only service in this stack that parses an untrusted request body: `express.json({ limit: '16kb' })`, Zod schema validation (`400` + field issues), a `website` honeypot field answered `200 {"ok":true}` without sending anything, `helmet`, and `express-rate-limit` at `5 / 10 min per IP` with `trust proxy` = loopback/link-local/uniquelocal (Caddy's `trusted_proxies static private_ranges`, `X-Real-IP` from `{http.request.client_ip}`), so a client cannot rotate its identity by forging `X-Forwarded-For` through Caddy |
| No new secrets | No SMTP credential is committed: `.env` ships `PERSONAL_SITE_SMTP_*` empty, so the API runs in **dry-run** (nodemailer `jsonTransport` — the message is logged, never sent) and `PERSONAL_SITE_REQUIRE_SMTP` defaults off. Turning mail on is a `.env` edit plus a restart, no rebuild. Nothing else was added: no database, no token, no API key |
| Build-time URL | `SITE_URL` is baked at build time (canonical/OG/sitemap/RSS) — it is configuration, not a secret. `./scripts/start-homelab.sh` warns when it disagrees with `PERSONAL_SITE_DOMAIN` |
| Capped logging | `logging.options.max-size: 10m` / `max-file: 3`: Caddy logs every request at INFO, and an internet-facing access log that grows without bound is a disk-fill vector |

**Residual risk:** the contact form is a public mail relay by design — it forwards
a visitor-supplied message to one fixed recipient. It cannot be used to reach
arbitrary recipients (no recipient field is accepted and `MAIL_TO` comes from the
environment), and the volume is bounded by the two rate limiters, so the exposed
half is "someone can make the owner's inbox receive their text", which is the
feature. The web tier is a static build behind Caddy with no interpreter of
untrusted input beyond the reverse proxy itself.

### Vulnerability Scanning Workflow

A periodic CVE scanner is available:

- **`scan-vulnerabilities.sh`** — scans registry images derived from the split Compose files with Trivy (default) or Grype. JSON reports are supported by the parser; failed image scans now fail the run rather than silently producing an incomplete report. Generated reports and stderr logs are ignored by Git.
- **`docs/SECURITY_CVE_TRACKER.md`** — persistent record of CVEs (ID, severity, affected image/service, detection date, remediation status) + full remediation workflow.
- Recommended cron: weekly — see `docs/SECURITY_CVE_TRACKER.md §4.4`.

---

## `baobab-web` Access Controls (C4/C5)

`baobab-web` is enabled in `docker-compose.home.yml` and is reachable **only** through Traefik:

- [x] `traefik.enable=true`, router `baobab` with rule `Host(${BAOBAB_DOMAIN})`, entrypoint `websecure`, TLS via the `letsencrypt` resolver
- [x] Middleware chain `baobab-local-only,auth,crowdsec,ratelimit-gui,sec-headers` — the allowlist restricts it to localhost, LAN (`192.168.0.0/16`), WireGuard (`10.8.0.0/24`) and Docker ranges. `ratelimit-gui` (not the shared `ratelimit`) is required: a noVNC page load fires ~65 module requests in a second and then the `/websockify` handshake, which the small bucket answered `429` (T6)
- [x] No `ports:` mapping — nothing listens on the host, so `http://<host>:5800` no longer exists
- [x] Host paths mounted read-only below the scanned `/storage`: 12 curated home trees under `/storage/home/*` (`Videos`, `Documents`, `Downloads`, `Pictures`, `Music`, `Public`, `Desktop`, `Calibre Library`, `snap`, `.cache`, `.vscode`, `.vscode-server`), plus `/mnt/disk1`, `/mnt/disk2`, `/var/log`
- [x] `/storage` itself is a bind mount of the **root-owned `/srv/baobab`** on the host root filesystem — no host data is reachable through it, and `./scripts/start-homelab.sh` refuses to start unless it holds only the bind-mount targets Docker creates (`home`, `disk1`, `disk2`, `log`, plus the curated trees under `home`). It is not `:ro` only because Docker has to create those targets inside it; mode `0755` `root:root` already denies uid 1000 any write. It is required for correctness, not for access: baobab's GUI-started scans skip children on another device (`ScanFlags.EXCLUDE_MOUNTS` unless `--all-file-systems`), so with `/storage` on the container overlayfs every rescan from the web UI showed the 12 curated trees as empty 4 KB folders (AGENTS.md, `baobab-web` wiring quirks)
- [x] `USER_ID`/`GROUP_ID=1000` so the GUI keeps writing `./baobab/config` as the host user
- [x] `WEB_FILE_MANAGER=0` / `WEB_TERMINAL=0` are set, but they are v3-era switches and **no-ops** in baseimage-gui 4.x. The real control is that this image has no taskbar or launcher: the served `/`, `app/ui.js` and `app/webdata.js` expose no file-manager/terminal surface, so a browser session cannot be turned into a shell (verified 2026-11-22). The vars stay pinned in case a baseimage bump reintroduces a launcher
- [x] Narrowing done (closes C4): the whole-home `/home/<user>:ro` mount is gone. `.ssh`, `.gnupg`, `.pki`, `.docker`, `.config`, `.local` (keyrings) and `.*_history` are **not** mounted — the app runs as uid 1000, so anything mounted is readable through it

Verification after a rebuild:

```sh
docker exec baobab-web ls /storage                 # home, disk1, disk2, log
docker exec baobab-web ls /storage/home            # the 12 curated home trees
docker exec baobab-web stat -c '%d %n' /storage /storage/home /storage/home/Documents
#   -> all three must print the SAME device number; otherwise GUI-started
#      scans (This Device tiles, Reload, recent locations) silently skip the
#      curated trees and the UI shows them as 4 KB folders.
docker exec baobab-web sh -c 'getent passwd app'   # must show uid 1000
docker inspect baobab-web --format '{{json .HostConfig.PortBindings}}'   # {}
```

---

## Summary Scorecard

| Category | Total | Resolved ✅ | Open ⚠️ | Accepted 🔵 |
|----------|-------|-------------|---------|------------|
| Secrets in git | 5 | 5 | 0 | 0 |
| Container isolation | 5 | 2 | 0 | 3 |
| Network exposure | 14 | 13 | 0 | 1 |
| Traefik config | 9 | 7 | 2 | 0 |
| Container hardening (H1–H7) | 7 | 4 | 1 | 2 |
| WireGuard + host firewall (W1–W5, U1–U7) | 12 | 6 | 2 | 4 |
| `markets` dashboard review (M1–M3) | 3 | 2 | 0 | 1 |
| CVE scanning | 13 | 10 | 0 | 3 |
| **Total** | **68** | **49** | **5** | **14** |

The `Container hardening` row had drifted: H1–H6 already existed while the row
still said 5, and H7 was added with the 2026‑11‑28 Home Assistant review, so the
row and the total now count the seven findings that are actually in the table.

The `WireGuard + host firewall` row is the 2026‑11‑23 review. W1, W2, W5, U1,
U5 and U6 are done (U5 deployed and verified 2026‑11‑23 22:19); its two
remaining open items are U3 (decide on `192.168.0.0/16`) and U7 (optional DNS
fallback), while W3/W4/U2/U4 are accepted.

The 2026‑12‑08 publication gate changed none of the counts above: it redacted
identifiers from the unencrypted files, verified at blob level that no
git-crypt-protected path was ever committed in plaintext, and stopped tracking
the two generated files. It also confirmed that the **five `⚠️ Open` items are
runtime posture, not repository contents** (T3/T4 wildcard CORS on an
IP-allowlisted router, H2 floating image tags, U3 the `192.168.0.0/16` allowlist
every reader chooses for their own LAN, U7 the host-only DNS fallback), so they
stay open here rather than being quietly closed by publication. What publishing
*does* make permanent is the identifiers still present in git history — see the
publication gate section at the top.

The `markets` row is the 2026‑11‑23 new-service review: M1 (keep-alive request
desync) is fixed in `markets/server.py` with raw-socket regression checks in
`markets/tests/test_server.py`, M3 (vendored Chart.js provenance) is recorded,
and M2 (`?refresh=1`) is accepted. It has no `⚠️ Open` item, so the deploy can
go ahead as-is.

The 2026‑11‑28 `homeassistant` review adds one accepted item (H7 — the upstream
image runs as root) and no open ones: its controls are listed in the dated section
above, and `tests/status/test_homeassistant.sh` asserts them (no published port,
no `auth` middleware, WebSocket `101` through `ratelimit-gui`, `cap_drop: ALL` +
`NET_RAW`, not privileged, state directory outside the repo).

The 2026‑12‑07 `personal-site` review adds one accepted item and no open ones:
N14 (the portfolio is the stack's first public, unauthenticated router — that is
the requirement, not an oversight), bounded by CrowdSec + Traefik `ratelimit`, the
contact API's own per-IP limiter, Zod validation with a honeypot, and the contact
container sitting on `personal-site-net` only. Its controls are in the dated
section above; `tests/status/test_personal_site.sh` asserts the network placement,
the hardening flags, the Caddy-owned security headers and the contact API's
`400`/`200`/`404` behaviour.
