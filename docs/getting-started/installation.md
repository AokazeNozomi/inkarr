# Installation

Inkarr publishes native multi-arch container images for `linux/amd64` and `linux/arm64` based on `debian:trixie-slim`.

- `ghcr.io/aokazenozomi/inkarr` contains **zero** WebKitGTK, Rust, or JVM dependencies.
- `ghcr.io/aokazenozomi/inkarr-runner` runs the isolated multi-ecosystem extension runtime (`libwebkit2gtk-4.1-0` and `xvfb`, with optional JVM support via `--build-arg INSTALL_JVM=true`).

## Docker Compose (Recommended)

Download [`compose.yaml`](https://raw.githubusercontent.com/AokazeNozomi/inkarr/main/compose.yaml), generate and export a `RUNNER_TOKEN`, and start both containers:

```bash
curl -fsSLO https://raw.githubusercontent.com/AokazeNozomi/inkarr/main/compose.yaml
export RUNNER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d
```

Open `http://localhost:8092` to complete initial administrator account setup.

!!! warning "Fail-Closed `RUNNER_TOKEN`"
    `compose.yaml` refuses to start unless `RUNNER_TOKEN` is set in your shell or `.env` file. Always generate a strong secret (for example `openssl rand -hex 32`) before running `docker compose up -d`.

## Security Hardening Defaults

The default Compose stack runs both services with:

- `read_only: true` root filesystems and writable `/tmp` `tmpfs` mounts
- `cap_drop: [ALL]` and `no-new-privileges:true`
- `inkarr` running as `1000:10000` (configurable via `PUID` / `PGID`) with atomic `0664` file / `0775` directory permissions
- `inkarr-runner` running as `65532:65532` with **zero** `/config` or `/data` mounts and `ALLOW_JVM_EXTENSIONS=false`

## Environment Variables

See `.env.example` in the repository root for all supported variables, including reverse-proxy trust (`AUTH_MODE=external` and `TRUSTED_PROXIES`), download clients, Komga, AniList hydration, JP proxy settings, and UniSeerr webhooks.
