# syntax=docker/dockerfile:1

# ---- dependencies -----------------------------------------------------------
# Separate layer so `docker build` reuses it until package-lock.json changes.
FROM node:24-alpine AS deps

# A build log is not an audit report. Left alone, `npm ci` prints three blocks that
# change nothing about what gets installed and bury the real build output: the
# "N packages are looking for funding" line (`--no-fund`), npm's own "new major
# version available" notice (the update notifier), and an advisory summary whose own
# advice — `npm audit fix --force` — jumps majors and can break the Astro build.
# `--no-audit` also drops a registry round-trip per build. Triage is a deliberate
# step instead: `npm run audit` / `npm run audit:fix` (see README), or the gate below.
ENV NPM_CONFIG_UPDATE_NOTIFIER=false \
    NPM_CONFIG_FUND=false

WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund

# Opt-in gate: `--build-arg AUDIT=1` fails the build while npm reports an advisory
# for the resolved tree, so a release build can prove the log is clean. Off by
# default because `up` builds this image and a fresh advisory must not be able to
# break `./scripts/start-homelab.sh`. Note what this can and cannot mean: the runtime
# stage below copies `dist/` only, so no `node_modules` from this tree ever ships —
# an advisory here is a build-toolchain issue, not a runtime one.
ARG AUDIT=0
RUN if [ "$AUDIT" = "1" ]; then npm audit --audit-level=moderate; fi

# ---- build ------------------------------------------------------------------
FROM deps AS build
WORKDIR /app
COPY . .

# Canonical URL, baked into the canonical tags, Open Graph URLs, sitemap and RSS feed.
ARG SITE_URL=https://example.com
ENV SITE_URL=${SITE_URL}

RUN npm run build

# ---- runtime ----------------------------------------------------------------
FROM caddy:2-alpine AS runtime

# caddy:2-alpine runs as root and ships no unprivileged account, so create one (uid 10001).
# `-S` system account, `-D` no password, `-H` no home directory, shell /bin/false.
RUN addgroup -S -g 10001 caddy \
 && adduser -S -D -H -u 10001 -G caddy -h /tmp/caddy -s /bin/false caddy \
 && mkdir -p /tmp/caddy/config /tmp/caddy/data \
 && chown -R caddy:caddy /tmp/caddy

# Writable scratch paths point at tmpfs so the root filesystem can stay read-only.
ENV XDG_CONFIG_HOME=/tmp/caddy/config \
    XDG_DATA_HOME=/tmp/caddy/data \
    HOME=/tmp/caddy \
    CONTACT_UPSTREAM=contact:3000

COPY Caddyfile /etc/caddy/Caddyfile
COPY --from=build /app/dist /srv

USER caddy
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD wget -q -O /dev/null http://127.0.0.1:8080/healthz || exit 1

CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
