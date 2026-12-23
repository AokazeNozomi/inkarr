# Extensions & Trust Gate

Inkarr ships with **zero built-in gray-area scrapers or DRM circumvention**. Third-party manga, comics, and doujinshi adapters live in user-added community repositories loaded through `AokazeNozomi/unisource` inside the isolated `inkarr-runner` sidecar.

## Supported Ecosystems

| Ecosystem | Runtime | Default State |
| --- | --- | --- |
| **`aidoku`** | WASM + `PublicHttpClient` | Enabled (gated by `UnisourceTrustGate`) |
| **`paperback`** | QuickJS + `PublicHttpClient` | Enabled (gated by `UnisourceTrustGate`) |
| **`mangayomi`** | JS + `PublicHttpClient` | Enabled (gated by `UnisourceTrustGate`) |
| **`tachi`** (Tachi/Mihon) | JVM + static bytecode deny-list (experimental/deferred execution) | Disabled by default (`ALLOW_JVM_EXTENSIONS=false`) |

### Optional JVM Extensions (`tachi`)

Default `inkarr-runner` container images omit the JVM to keep image size and attack surface minimal. Catalog discovery, signing-key pinning, and static JVM bytecode scanning are implemented and fail closed behind `ALLOW_JVM_EXTENSIONS=false`. Full JVM worker execution is experimental/deferred until a dedicated JVM worker process is wired. Building `Dockerfile.runner` with `--build-arg INSTALL_JVM=true` and setting `ALLOW_JVM_EXTENSIONS=true` only enables the gated JVM scaffolding while keeping static bytecode deny-list checks enforced.

## Sandboxing Guarantees

- `inkarr-runner` mounts **zero** `/config` or `/data` volumes and runs `read_only: true` as unprivileged user `65532:65532`.
- Outbound HTTP requests enforce DNS-pinned `PublicHttpClient` checks with pre-DNS rejection of internal, reserved, and single-label domains, and `/rpc/v1/media/fetch` enforces host-pinned requests (with optional `JP_PROXY_URL` egress routing).
- Fetched chapter media streams back to `inkarr` core across the authenticated runner boundary protected by constant-time `X-Runner-Token` (`RUNNER_TOKEN`) verification.
- Per-extension settings whose key names resemble credentials, tokens, or cookies are masked as `[REDACTED]` in API responses and registered with `SecretRedactor`.

## `UnisourceTrustGate` Approval Workflow

Every installed or updated extension bundle passes through `UnisourceTrustGate` before it can execute:

1. Add a repository in **Extensions** with its name, index URL, and ecosystem (`POST /api/v1/extensions/repos`).
2. Sync the repository (`POST /api/v1/extensions/repos/{repoId}/sync`) and install a bundle (`POST /api/v1/extensions/{extensionId}/install`).
3. New bundles enter **`pending_approval`**; updated bundles whose SHA-256 digest differs from the previously approved hash enter **`digest_changed`** and fail closed.
4. Open **Review Trust Gate** to inspect:
   - Declared **ecosystem** (`aidoku`, `paperback`, `mangayomi`, `tachi`) and **version**
   - Full **SHA-256 digest** (and **previous approved digest** if changed)
   - Declared **languages** and **content rating**
5. Install the bundle first so its SHA-256 digest can be verified; **Approve** remains disabled until the bundle is installed with a non-empty digest.
6. Explicitly click **Approve**, sending `{ "expectedSha256": "<sha256>" }` (`POST /api/v1/extensions/{extensionId}/approve`), or **Disable** (`POST /api/v1/extensions/{extensionId}/disable`).

Removing a repository (`DELETE /api/v1/extensions/repos/{repoId}`) immediately clears its bundles from the Extensions view.
