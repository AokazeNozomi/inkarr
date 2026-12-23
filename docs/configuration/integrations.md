# Integrations & Komga

Inkarr separates secrets (configured strictly via environment variables) from non-secret status (`GET /api/v1/system/summary`) and persisted runtime preferences (`GET /api/v1/settings`, `PUT /api/v1/settings`). Secret values are never echoed back in API responses or logs.

## Indexers & Download Clients

| Service | Environment Variables | Purpose |
| --- | --- | --- |
| **Prowlarr** | `PROWLARR_URL`, `PROWLARR_API_KEY` | Interactive manga, comics, and doujinshi release search (`GET /api/v1/releases/search`) and grabbing |
| **SABnzbd** | `SABNZBD_URL`, `SABNZBD_API_KEY` | Usenet download fulfillment |
| **qBittorrent** | `QBITTORRENT_URL`, `QBITTORRENT_USERNAME`, `QBITTORRENT_PASSWORD` | BitTorrent download fulfillment |
| **Remote Path Mappings** | `REMOTE_PATH_MAPPINGS_JSON` | Maps download-client paths safely into `DATA_DIR` |

## Media Servers, Metadata & Companion Services

| Service | Environment Variables | Purpose |
| --- | --- | --- |
| **Komga** | `KOMGA_URL`, `KOMGA_API_KEY`, `KOMGA_LIBRARY_ID` | Triggers library refreshes after atomic `.cbz` import into `MANGA_DIR` or `DOUJINSHI_DIR` |
| **AniList** | `ANILIST_ENABLED` | Scoped metadata hydration (`POST /api/v1/library/{externalId}/actions/hydrate`) |
| **UniSeerr Webhook** | `WEBHOOK_URL`, `WEBHOOK_SECRET`, `WEBHOOK_INSTANCE_ID` | Optional HMAC-SHA256 signed Fulfillment Protocol v1 push updates |
| **Library Directories** | `MANGA_DIR`, `DOUJINSHI_DIR` | Read-only environment-configured destination paths |

## Authentication Modes

- **`AUTH_MODE=local` (default):** Initial setup enforces a minimum 10-character password, Argon2id hashing, HttpOnly SameSite cookies, and same-origin CSRF checks.
- **`AUTH_MODE=external`:** Delegates authentication to your reverse proxy (for example Authelia). Set `TRUSTED_PROXIES` to the proxy IP/CIDR allowlist so `Remote-User` headers are only accepted from trusted hops. When unauthenticated, the web UI displays an External Authentication Required screen with a Retry button and zero password inputs.

## Persisted Runtime Preferences

Configure non-secret pipeline defaults in **Settings** (`PUT /api/v1/settings`):

- **`autoHydrateAniList`** (default `true`): Automatically hydrate AniList metadata for newly imported manga works.

## JP Egress Proxy

Set `JP_PROXY_URL` on `inkarr-runner` to route outbound runner requests for geo-restricted hosts (including host-pinned `/rpc/v1/media/fetch` requests enforced with DNS-pinned `PublicHttpClient` and pre-DNS rejection of internal/reserved/single-label domains).

!!! warning "Proxy Egress Hardening (DNS Rebinding / SSRF)"
    `JP_PROXY_URL` must itself be egress-only and ACL-restricted against RFC1918 private networks (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local (`169.254.0.0/16`), and loopback addresses (`127.0.0.0/8`, `::1`). Blocking private and loopback destinations at the proxy layer prevents DNS rebinding against internal services.
