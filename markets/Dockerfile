# syntax=docker/dockerfile:1
# Markets dashboard: stdlib-only Python service that serves the static UI plus
# /api/dashboard and /api/healthz. No pip install, no shell entrypoint: the
# container runs unprivileged and Traefik terminates TLS in front of it.
FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    MARKETS_BIND=0.0.0.0 \
    MARKETS_PORT=8080 \
    MARKETS_CACHE_DIR=/tmp/markets-cache

# Dedicated unprivileged uid. The cache directory must be writable by it
# because the server persists upstream responses there (stale-while-error).
RUN groupadd --gid 10001 markets \
    && useradd --uid 10001 --gid markets --no-create-home \
       --shell /usr/sbin/nologin markets \
    && mkdir -p /tmp/markets-cache \
    && chown 10001:10001 /tmp/markets-cache

WORKDIR /app
COPY server.py instruments.json ./
COPY static ./static

USER 10001:10001
EXPOSE 8080

# python:3.11-slim ships no curl/wget; this stdlib probe keeps it that way.
HEALTHCHECK --interval=60s --timeout=5s --start-period=20s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/api/healthz', timeout=4).read(1)"]

ENTRYPOINT ["python", "server.py"]
