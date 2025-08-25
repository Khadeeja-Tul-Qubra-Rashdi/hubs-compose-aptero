# syntax=docker/dockerfile:1
ARG ALPINE_VERSION=3.21.3
ARG ELIXIR_VERSION=1.16.3
ARG ERLANG_VERSION=25.3.2.20

# ── Base image with hex/rebar installed ───────────────────────────────────────
FROM hexpm/elixir:${ELIXIR_VERSION}-erlang-${ERLANG_VERSION}-alpine-${ALPINE_VERSION} AS base
RUN mix do local.hex --force, local.rebar --force

# ── Dev image (optional) ──────────────────────────────────────────────────────
FROM base AS dev
RUN apk add --no-cache \
    git \
    inotify-tools
# NOTE: these files live under services/reticulum/container in your repo
COPY services/reticulum/container/dev-perms.pem /etc/perms.pem
COPY services/reticulum/container/trapped-mix /usr/local/bin/trapped-mix
WORKDIR /code
# Healthcheck over HTTP to avoid self-signed cert issues in dev
ENV HEALTHCHECK_URL=http://localhost:4000
HEALTHCHECK CMD wget --no-verbose --tries=1 --spider ${HEALTHCHECK_URL}/stream-offline.png
CMD sh -c "PERMS_KEY=\"$(cat /etc/perms.pem)\" mix phx.server"

# ── Builder for release ───────────────────────────────────────────────────────
FROM base AS builder
RUN apk add --no-cache nodejs yarn git build-base
WORKDIR /app
# IMPORTANT: copy only the Reticulum app from the root context
COPY services/reticulum/ ./
# (redundant if inherited, but harmless)
RUN mix do local.hex --force, local.rebar --force
RUN mix deps.get
# If you have assets steps for this env, add them here before release:
# RUN MIX_ENV=turkey mix assets.setup
# RUN MIX_ENV=turkey mix assets.build
RUN MIX_ENV=turkey mix release

# ── Self-signed certs stage (kept if your run script expects them) ───────────
FROM alpine/openssl AS certr
WORKDIR /certs
RUN openssl req -x509 -newkey rsa:2048 -sha256 -days 36500 -nodes \
      -keyout key.pem -out cert.pem -subj '/CN=ret' \
 && cp cert.pem cacert.pem

# ── Final runtime image ───────────────────────────────────────────────────────
FROM alpine:${ALPINE_VERSION}
RUN mkdir -p /storage && chmod 777 /storage
WORKDIR /ret

# Copy the release produced by the builder
COPY --from=builder /app/_build/turkey/rel/ret/ ./

# Copy certs if your runtime expects them (safe to keep)
COPY --from=certr /certs ./

# Use explicit repos (helps behind corporate proxies) and install runtime deps
RUN set -eux; \
    echo "http://dl-cdn.alpinelinux.org/alpine/v3.21/main"      >  /etc/apk/repositories; \
    echo "http://dl-cdn.alpinelinux.org/alpine/v3.21/community" >> /etc/apk/repositories; \
    apk update; \
    apk add --no-cache bash openssl-dev openssl jq libstdc++ coreutils ca-certificates; \
    update-ca-certificates || true

# Run script (fix CRLF on Windows and ensure executable)
COPY services/reticulum/container/prod-run.sh /run.sh
RUN sed -i 's/\r$//' /run.sh && chmod +x /run.sh

# Create a minimal runtime config template inside the image (no external file needed)
RUN set -eux; \
    mkdir -p /home/ret; \
    cat > /home/ret/config.toml.template <<'EOF'
# Minimal Reticulum runtime config for local dev (HTTP)
[server]
host   = "localhost"
port   = 4000
scheme = "http"

[storage]
path = "storage/dev"

[cors]
allowed_origins = ["*"]
EOF

CMD ["bash", "/run.sh"]
