#!/bin/sh
set -eu

PORT="${PORT:-8080}"
BACKEND_PORT="${API_SERVER_PORT:-8081}"
DATA_DIR=/app/data

mkdir -p "$DATA_DIR"

echo "boot: NOFX starting — public port ${PORT}, backend on 127.0.0.1:${BACKEND_PORT}"

# ---------------------------------------------------------------------------
# DATA_ENCRYPTION_KEY — AES-256-GCM key for exchange credentials at rest.
#
# Must be byte-identical on every boot or previously stored credentials cannot
# be decrypted. ${{secret(N)}} re-evaluates per read on a live service, so the
# value is derived instead: SHA-256 of one stable secret, base64-encoded, which
# is exactly 32 bytes and deterministic across boots and replicas.
# ---------------------------------------------------------------------------
if [ -n "${DATA_ENCRYPTION_KEY:-}" ]; then
    echo "boot: DATA_ENCRYPTION_KEY supplied by operator, using it verbatim"
elif [ -n "${NOFX_ENCRYPTION_SECRET:-}" ]; then
    DATA_ENCRYPTION_KEY=$(printf '%s' "$NOFX_ENCRYPTION_SECRET" | openssl dgst -sha256 -binary | openssl base64 -A)
    export DATA_ENCRYPTION_KEY
    echo "boot: derived DATA_ENCRYPTION_KEY from NOFX_ENCRYPTION_SECRET (sha256, 32 bytes)"
else
    echo "boot: FATAL — set NOFX_ENCRYPTION_SECRET (any stable random string) or DATA_ENCRYPTION_KEY." >&2
    echo "boot: this key decrypts stored exchange API credentials; refusing to invent one." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# RSA_PRIVATE_KEY — transport encryption only (the browser encrypts API keys to
# this public key; the server decrypts and re-encrypts at rest with the AES key
# above). A PEM is multi-line and kilobyte-scale, which a Railway template
# variable cannot carry faithfully, so it is generated once onto the volume.
# ---------------------------------------------------------------------------
RSA_KEY_FILE="$DATA_DIR/rsa_private_key.pem"
if [ -n "${RSA_PRIVATE_KEY:-}" ]; then
    echo "boot: RSA_PRIVATE_KEY supplied by operator, using it verbatim"
elif [ -s "$RSA_KEY_FILE" ]; then
    RSA_PRIVATE_KEY=$(cat "$RSA_KEY_FILE")
    export RSA_PRIVATE_KEY
    echo "boot: loaded RSA private key from $RSA_KEY_FILE"
else
    openssl genrsa -out "$RSA_KEY_FILE" 2048 2>/dev/null
    chmod 600 "$RSA_KEY_FILE"
    RSA_PRIVATE_KEY=$(cat "$RSA_KEY_FILE")
    export RSA_PRIVATE_KEY
    echo "boot: generated a new 2048-bit RSA private key at $RSA_KEY_FILE"
fi

# The app rejects a missing or short JWT_SECRET itself with a clear message;
# say so here too, since a panic in Go's output is easy to miss in a deploy log.
if [ -z "${JWT_SECRET:-}" ]; then
    echo "boot: FATAL — JWT_SECRET is required (32+ bytes of random text)." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# nginx: serves the SPA on $PORT and proxies /api to the backend.
#
# worker_processes is pinned because nginx's `auto` reads the *host's* core
# count (48 on Railway) rather than the container's quota.
# ---------------------------------------------------------------------------
sed -i 's/^worker_processes.*/worker_processes 2;/' /etc/nginx/nginx.conf

cat > /etc/nginx/http.d/default.conf <<NGINX
# Railway's edge overwrites a client-supplied X-Forwarded-For, so the leftmost
# entry is the real client. Collapse the header to that single value: gin's
# ClientIP() then returns the user rather than Railway's rotating edge address,
# which is what makes the login rate limiter per-client instead of global.
map \$http_x_forwarded_for \$real_client_ip {
    "~^\s*(?P<first>[^,\s]+)"  \$first;
    default                     \$remote_addr;
}

map \$http_x_forwarded_proto \$forwarded_proto {
    ""      \$scheme;
    default \$http_x_forwarded_proto;
}

map \$http_upgrade \$connection_upgrade {
    ""      close;
    default upgrade;
}

server {
    listen ${PORT} default_server;
    listen [::]:${PORT} default_server;
    server_name _;

    root /usr/share/nginx/html;
    index index.html;

    # Headers are set only here. A location block that declares an add_header of
    # its own drops every inherited one, so none of the blocks below set any.
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Content-Security-Policy "frame-ancestors 'none'" always;

    gzip on;
    gzip_types text/plain text/css application/json application/javascript image/svg+xml;
    gzip_min_length 1024;

    client_max_body_size 8m;

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    location /api/ {
        proxy_pass http://127.0.0.1:${BACKEND_PORT}/api/;
        proxy_http_version 1.1;

        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$real_client_ip;
        proxy_set_header X-Forwarded-For   \$real_client_ip;
        proxy_set_header X-Forwarded-Proto \$forwarded_proto;
        proxy_set_header X-Forwarded-Host  \$host;

        proxy_set_header Upgrade    \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;

        # An AI trading cycle calls a model provider and an exchange in one
        # request, so the read timeout has to outlast a slow completion.
        proxy_connect_timeout 30s;
        proxy_send_timeout    300s;
        proxy_read_timeout    300s;
        proxy_buffering       off;
    }
}
NGINX

nginx -t

# nginx daemonises; the backend stays in the foreground so that when it dies the
# container dies with it and Railway restarts. Railway's health check probes
# /api/health *through* nginx, so a dead nginx fails the check even though the
# backend is alive.
nginx
echo "boot: nginx started on ${PORT}"

exec /app/nofx
