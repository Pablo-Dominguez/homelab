# AGENTS.md

Self-hosted homelab orchestrated with Docker Compose: media streaming (Stremio), DNS/ad-block (AdGuard), reverse proxy (Traefik) + CrowdSec, VPN (Gluetun, WireGuard), and personal finance (Beancount/Fava).

## Secrets: git-crypt is NOT unlocked here

Secrets are tracked in git but encrypted with git-crypt (see `.gitattributes`). On this machine `git-crypt` is not installed/unlocked, so **these files are ciphertext even in the working tree — never read, edit, or write them**:

`.env`, `traefik/acme.json`, `wireguard/*`, `windscribe.ovpn`, `adguard/conf/*`, `crowdsec/config/*credentials.yaml`, `homepage/config/*`, `bean_folder/**/*.bean`, `*.ovpn`

Doing so corrupts them or leaks secrets in plaintext. Any task needing values from `.env` (e.g. verifying compose interpolation) requires the user to unlock git-crypt first. Never commit plaintext secrets and never remove a `git-crypt` attribute from `.gitattributes`.

## Compose layout

The stack is split across 8 compose files, merged in a fixed order:

```
docker-compose.base.yml
docker-compose.proxy.yml     # socket-proxy, traefik, crowdsec, whoami
docker-compose.vpn.yml       # duckdns, wg-easy, gluetun
docker-compose.media.yml     # stremio, jackett, flaresolverr, comet
docker-compose.home.yml      # adguardhome, homepage, portainer, doku, (disabled baobab)
docker-compose.services.yml  # fava, price-fetcher
docker-compose.immich.yml    # immich-server, -machine-learning, -postgres, -redis
docker-compose.nextcloud.yml # nextcloud-app, -postgres, -redis
```

- `docker-compose.full.yml` is **generated** by `./start-homelab.sh` (`docker compose config --no-interpolate`). Never edit it directly; edit the split files, then regenerate.
- `./start-homelab.sh` brings the stack up; `./stop-homelab.sh` takes it down. Use these, not `docker compose up` on a single file.
- Validate the merge without touching runtime or needing decrypted secrets (compose auto-loads `.env` and will hard-fail on the ciphertext, so an empty env file is required): `docker compose --env-file /dev/null -f docker-compose.base.yml -f docker-compose.proxy.yml -f docker-compose.vpn.yml -f docker-compose.media.yml -f docker-compose.home.yml -f docker-compose.services.yml -f docker-compose.immich.yml -f docker-compose.nextcloud.yml config --no-interpolate -q`. Without `--env-file /dev/null` this fails while `.env` is encrypted; `./start-homelab.sh` / `./stop-homelab.sh` also need `.env` decrypted.
- Required vars use `${VAR:?msg}`; the value comes from `.env`. Interpolated vars (e.g. `HOMEPAGE_ALLOWED_HOSTS=192.168.1.100:3005`, `HOME_SERVER_IP`-style) reference the host at `192.168.1.100`.
- Container data for Immich lives **outside the repo** on the data drive, and is not git-crypt encrypted: `${IMMICH_UPLOAD_LOCATION}` (default `/mnt/disk1/immich`, the upload root) and `/mnt/disk1/external_libraries` (mounted read-only via `/mnt/external`, pre-existing collections). `./start-homelab.sh` preflights these paths — it refuses to start unless `/mnt/disk1` is a real mount and each path resolves onto it, so a missing drive cannot make Docker write into the root filesystem instead.
- Nextcloud splits state: the webroot (`config/config.php`, `apps/`) is the named volume `nextcloud-html`, while the user data is the bind mount `${NEXTCLOUD_DATA_DIR:-/mnt/disk2/nextcloud}` → `/var/www/html/data`. That directory must exist and be owned by `www-data` (uid 33) *before* starting — Nextcloud cannot create it, and Apache writing as www-data is what the install wizard needs. `./start-homelab.sh` preflights it too (exists, on a real mount, owned by uid 33), because the failure otherwise only surfaces as "Cannot create or write into the data directory /var/www/html/data" in the browser.

## Service wiring quirks

- Traefik uses `providers.docker.exposedbydefault=false` — services must opt in with `traefik.enable=true` labels. Reverse proxy reaches Docker via `socket-proxy` (TCP `socket-proxy:2375`), never the raw socket directly from app containers.
- VPN-bound services (`stremio`, `jackett`, `flaresolverr`, `comet`) use `network_mode: service:gluetun`; their traffic exits through the VPN tunnel. All their ports are reachable only via the gluetun container.
- `homepage` (port 3005) and `portainer` intentionally have **no Traefik labels** — LAN-only. `adguardhome` runs `53`, `3001` (one-time setup wizard), `3002` (dashboard).
- `stremio` is built from the repo `Dockerfile` (custom ffmpeg/VA-API build, expects host GPU at `/dev/dri`, `/dev/kfd`; `group_add` 44/992).
- `fava` serves the Beancount ledger from `bean_folder/`; `price-fetcher` regenerates `bean_folder/**/prices.bean` on a 24h loop (Yahoo Finance via `pricehist`). `prices.bean` is gitignored.

## Workflow

- Nextcloud major upgrades use `./upgrade-nextcloud.sh [TARGET_MAJOR]` (default `35`). Nextcloud only allows **one major version per upgrade**, so the script hops 30→31→…→TARGET, pulling each `nextcloud:<N>-apache` tag, waiting for the entrypoint's `occ upgrade` to finish (polling `occ status`), then regenerating `docker-compose.full.yml`. Needs a decrypted `.env` and sudo.
- Validation for compose changes is `docker compose ... config -q` plus reading merged output. Runtime status scripts live in `tests/status/` (driven by `tests/status/run_all.sh`) and security checks in `audit/` (driven by `audit/run-all.sh`) — both are manual, not wired into `start-homelab.sh`.
- `README.md` is a from-scratch deployment manual and predates the split-compose layout — treat it as context, not as the current ground truth.
- `SECURITY.md` tracks the security posture; keep it updated when access control changes.
