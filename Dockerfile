# Base images are pinned by digest (Dependabot's docker ecosystem bumps them);
# the tag is kept alongside for humans. uv is pinned by version.
FROM node:26-alpine@sha256:ef24c5053d50fdc3e4e56eb4e7ddb7861874ab0fdc797046ba897581deb8e868 AS frontend
WORKDIR /src
COPY frontend/package*.json ./
RUN npm ci
COPY frontend/ .
RUN npm run build

# Python 3.14 on Debian 13.8 (libc6 2.41-12+deb13u6, passwd 1:4.17.5-0+deb13u1).
FROM python:3.14-slim@sha256:f184ac0582d6fbb935f7398493e0e2dc0a378afb0ee0ce9fe9cf42529e419f76 AS backend
ARG BUILD_VERSION=dev
ARG BUILD_SHA=unknown
ARG BUILD_DATE=unknown
# The base still carries OpenSSL and zstd versions with fixable HIGH CVEs.
# Upgrade these together from Debian security until the pinned base includes
# OpenSSL 3.5.10 and zstd 1.5.7+dfsg-1+deb13u1 or newer.
RUN apt-get update \
    && apt-get install -y --no-install-recommends --only-upgrade \
        libssl3t64 openssl openssl-provider-legacy libzstd1 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=ghcr.io/astral-sh/uv:0.12.8 /uv /usr/local/bin/uv
WORKDIR /app
COPY backend/pyproject.toml ./
COPY backend/app ./app
RUN python3 -c 'import json,sys; print(json.dumps({"version":sys.argv[1],"sha":sys.argv[2],"built_at":sys.argv[3]}))' \
    "$BUILD_VERSION" "$BUILD_SHA" "$BUILD_DATE" > /app/VERSION
RUN uv pip install --system --no-cache .
# The base image ships pip only so users can install things; this image never
# does (uv installed everything above, uvicorn is what runs). pip's vendored
# copies of msgpack and setuptools are what the image scan flags, and they
# are only patched when the base image ships a newer pip, so drop pip entirely.
RUN uv pip uninstall --system pip && rm -f /usr/local/bin/pip
COPY fixtures/ /app/fixtures/
COPY --from=frontend /src/dist /app/static
RUN useradd -r -u 10001 -d /app -s /usr/sbin/nologin app \
    && mkdir -p /data && chown -R app:app /data
# /data is no longer a database: PostgreSQL holds everything. The volume's only
# remaining job is the generated encryption key file, so a deployment that sets
# VCF_DOCTOR_SECRET_KEY needs no volume at all.
ENV VCF_DOCTOR_STATIC_DIR=/app/static \
    VCF_DOCTOR_DATA_DIR=/data
USER app
VOLUME ["/data"]
EXPOSE 8000
# Liveness, not readiness: an unhealthy container is a container something will
# restart, and restarting this one does not bring a database back. Readiness
# lives at /api/health/ready and is what a load balancer or a Kubernetes
# readinessProbe should ask. Needs no session; uses the stdlib, so no curl.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD python3 -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:8000/api/health/live')"
# Forwarded headers are handled by the app (trusted proxies setting), not
# by uvicorn, which would believe X-Forwarded-For from anyone.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--no-proxy-headers"]
