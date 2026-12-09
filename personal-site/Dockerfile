# syntax=docker/dockerfile:1

# ---- dependencies -----------------------------------------------------------
# Separate layer so `docker build` reuses it until package-lock.json changes.
FROM node:24-alpine AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci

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
