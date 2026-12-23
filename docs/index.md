# Inkarr

!!! warning "Beta Status"
    Inkarr is currently in **beta**. Features, configuration defaults, and API schemas may change before v1.0.

**Inkarr** is a self-hosted, zero-scraper Manga, Comics, and Doujinshi acquisition, CBZ packaging, and metadata hydration `*arr` service implementing Fulfillment Protocol v1.

## Architecture at a Glance

- **`inkarr` (Core Server, port `8092`)**: Hosts the React 19 web UI, self-hosted Swagger UI (`/api-docs`), SQLite state, Prowlarr and download-client ingestion, `7zip`/`libarchive-tools` streaming `.cbz` packaging and `ComicInfo.xml` injection, scoped AniList hydration, clean retail DLsite integration, and Komga refresh. Contains **zero** WebKitGTK, Rust, or JVM dependencies.
- **`inkarr-runner` (Isolated Sidecar, port `8093`)**: Executes user-added community repositories via `AokazeNozomi/unisource` (`aidoku`, `paperback`, `mangayomi`, and opt-in `tachi`) with **zero** `/config` or `/data` mounts, `read_only: true` root filesystem, DNS-pinned egress enforcement, and strict host-side SHA-256 `UnisourceTrustGate` checks.

## Quick Links

- [Installation & Docker Compose](getting-started/installation.md)
- [Integrations & Komga](configuration/integrations.md)
- [Extensions & `UnisourceTrustGate`](configuration/extensions.md)
- [API Overview & Self-Hosted Swagger UI](api/overview.md)
