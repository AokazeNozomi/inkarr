# AGENTS.md — Inkarr Engineering & Documentation Guidelines

## 1. Scope & Legal Boundary
- **Zero built-in gray-area scrapers or DRM circumvention** in `inkarr_core` or `inkarr_runner`.
- All third-party manga/comics/doujinshi adapters are user-added community repositories loaded through `AokazeNozomi/unisource` inside the isolated `inkarr-runner` sidecar and gated by SHA-256 / signing-key `UnisourceTrustGate`.
- DLsite integration uses `uniseerr_dlsite` strictly for legitimate retail catalog metadata and standard purchased archives (zero viewer tile descrambling in core).

## 2. Architecture & Security Invariants
- Strict one-way layering: `config/` → `storage/` → `clients/` → `pipeline/` → `services/` → `routes/` → `app.dart`.
- Cohesive classes; zero sprawling private helper chains; zero non-universal abbreviations.
- Keep `inkarr_core` free of `unisource`, WebKitGTK, Rust, and JVM dependencies.
- `inkarr-runner` runs `read_only: true`, zero `/config` or `/data` mounts, `65532:65532`, `X-Runner-Token` constant-time auth, `PublicHttpClient` injected into Aidoku/Paperback/Mangayomi loaders, mandatory host-side SHA-256 `UnisourceTrustGate` wrapper around `AidokuUnisourceLoader`, optional `ALLOW_JVM_EXTENSIONS` toggle + static JVM bytecode deny-list for Tachi/Mihon.
- Streaming `.cbz` packaging and `ComicInfo.xml` injection with atomic `0664`/`0775` (`1000:10000`) permissions.
- Fail closed on `AUTH_MODE=external` (`TRUSTED_PROXIES`), CSRF, `Content-Type: application/json`, `expectedSha256` TrustGate approval, and SSRF.
- Keep `docs/api/openapi.yaml` (verified by `verifyOpenApiRouteCoverage`) and MkDocs docs in sync on every change.
- Never commit private hostnames, LAN/Tailscale IPs, personal emails, local paths, or real credentials.
