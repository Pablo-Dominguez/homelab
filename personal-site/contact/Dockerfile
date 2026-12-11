# syntax=docker/dockerfile:1

# ---- dependencies -----------------------------------------------------------
FROM node:24-alpine AS deps

# Same quiet build as the web image (see ../Dockerfile for the reasoning): the funding
# line, the update-notifier notice and the advisory summary are noise in a build log.
ENV NPM_CONFIG_UPDATE_NOTIFIER=false \
    NPM_CONFIG_FUND=false

WORKDIR /app
COPY package.json package-lock.json* ./
# `--omit=dev` keeps the production image free of anything unneeded; there is no build step.
RUN npm ci --omit=dev --no-audit --no-fund || npm install --omit=dev --no-audit --no-fund

# Opt-in gate (same contract as the web image): `--build-arg AUDIT=1` fails on an
# advisory at moderate or above. It matters more here than there — this stage's
# `node_modules` is copied into the runtime image, so these modules are the ones
# actually exposed — which is also why the audit is `--omit=dev`.
ARG AUDIT=0
RUN if [ "$AUDIT" = "1" ]; then npm audit --omit=dev --audit-level=moderate; fi

# ---- runtime ----------------------------------------------------------------
FROM node:24-alpine AS runtime
WORKDIR /app
ENV NODE_ENV=production \
    PORT=3000

# node:24-alpine ships an unprivileged `node` user (uid 1000).
COPY --from=deps --chown=node:node /app/node_modules ./node_modules
COPY --chown=node:node package.json ./
COPY --chown=node:node src ./src

USER node
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

CMD ["node", "src/server.js"]
