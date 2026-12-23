# syntax=docker/dockerfile:1.7

FROM node:22-bookworm-slim AS frontend-builder
ENV SCARF_ANALYTICS=false
WORKDIR /src/frontend
COPY frontend/package.json frontend/package-lock.json* ./
RUN if [ -f package-lock.json ]; then npm ci; else npm install; fi
COPY frontend/ ./
RUN npm run build

FROM dart:3.14-sdk AS dart-builder
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential \
      clang \
      cmake \
      pkg-config \
      git \
      ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY pubspec.yaml pubspec.lock* analysis_options.yaml ./
COPY packages/inkarr_core/pubspec.yaml packages/inkarr_core/pubspec.yaml
COPY packages/inkarr_runner/pubspec.yaml packages/inkarr_runner/pubspec.yaml
RUN dart pub get
COPY packages/ packages/
RUN dart build cli --target=packages/inkarr_core/bin/inkarr.dart --output=/out

FROM debian:trixie-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      libsqlite3-0 \
      libargon2-1 \
      7zip \
      libarchive-tools \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10000 inkarr \
    && useradd --uid 1000 --gid 10000 --home-dir /app --shell /usr/sbin/nologin inkarr \
    && mkdir -p /app /config /data \
    && chown -R 1000:10000 /app /config /data

WORKDIR /app
COPY --from=dart-builder --chown=1000:10000 /out/bundle/ /app/
COPY --from=frontend-builder --chown=1000:10000 /src/frontend/dist/ /app/static/
COPY --chown=1000:10000 docs/api/openapi.yaml /app/docs/api/openapi.yaml

ENV STATIC_DIR=/app/static \
    PORT=8092 \
    CONFIG_DIR=/config \
    DATA_DIR=/data

USER 1000:10000
EXPOSE 8092

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/${PORT:-8092} && printf "GET /healthz HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n" >&3 && head -n 1 <&3 | grep -q "200"'

ENTRYPOINT ["/app/bin/inkarr"]
