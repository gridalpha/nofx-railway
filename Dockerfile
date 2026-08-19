# NOFX on Railway
#
# Upstream publishes two images — a Go backend and an nginx image holding the
# built React bundle — and a `Dockerfile.railway` that merges them. This repo is
# that merge plus an entrypoint that fixes three things the upstream Railway
# script gets wrong on a platform that recreates the container on every deploy:
#
#   1. It regenerates RSA_PRIVATE_KEY and DATA_ENCRYPTION_KEY at every boot.
#      DATA_ENCRYPTION_KEY is the AES-256-GCM key for exchange API credentials
#      at rest, so a new one on each deploy makes every stored credential
#      permanently undecryptable. Here it is derived deterministically from
#      NOFX_ENCRYPTION_SECRET, and the RSA key is persisted on the volume.
#   2. It ends in `tail -f /dev/null`, so the container outlives a dead backend
#      and Railway reports a healthy service forever. Here the backend is the
#      foreground process and the health check goes through nginx to it.
#   3. Its nginx never forwards X-Forwarded-For or X-Forwarded-Proto, so gin's
#      ClientIP() resolves to Railway's rotating edge address and the login
#      rate limiter collapses into one bucket for the whole internet.

FROM ghcr.io/nofxaios/nofx/nofx-backend:latest AS backend
FROM ghcr.io/nofxaios/nofx/nofx-frontend:latest AS frontend

FROM alpine:3.22

RUN apk add --no-cache ca-certificates tzdata nginx openssl tini

# Go binary plus the TA-Lib shared objects it links against.
COPY --from=backend /app/nofx /app/nofx
COPY --from=backend /usr/local/lib/libta_lib* /usr/local/lib/

# Built React bundle.
COPY --from=frontend /usr/share/nginx/html /usr/share/nginx/html

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh && mkdir -p /app/data

WORKDIR /app

# The backend listens on loopback only; nginx owns $PORT and proxies /api to it.
# DB_TYPE is the default this image is built for — set DB_TYPE=sqlite to override,
# which lands the file on the same volume via the app's own data/data.db default.
# TINI_SUBREAPER because Railway starts the container through its own init, so
# tini is not PID 1 and cannot reap orphaned nginx workers without registering.
ENV API_SERVER_PORT=8081 \
    DB_TYPE=postgres \
    TINI_SUBREAPER=1

EXPOSE 8080

ENTRYPOINT ["/sbin/tini", "--", "/entrypoint.sh"]
