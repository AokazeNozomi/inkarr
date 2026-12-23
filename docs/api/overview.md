# API Overview & Interactive Reference

Inkarr exposes a typed Fulfillment Protocol v1 and management HTTP API documented by `docs/api/openapi.yaml` and served directly from your running instance.

## Self-Hosted Swagger UI

Once signed in, open **`/api-docs`** on your Inkarr server (for example `http://localhost:8092/api-docs`).

The Swagger UI bundle is compiled into the container image by Vite with:

- Zero external CDN requests (only `swagger-ui.css` and `swagger-ui-bundle.js` copied to `/app/static/swagger-ui/`)
- Zero inline JavaScript (compatible with `script-src 'self'`)
- `validatorUrl: null`
- `persistAuthorization: false`
- OpenAPI 3.1 schema served at `/api-docs/openapi.yaml`

## Authentication & Request Contract

All API endpoints (except `/healthz` and `/api/v1/auth/{status,setup,login}`) require either an authenticated browser session cookie, a trusted external proxy header (`AUTH_MODE=external` with `TRUSTED_PROXIES`), or a valid `X-Api-Key` header.

Mutating JSON endpoints (`POST`, `PUT`, `PATCH`) enforce `Content-Type: application/json` (sending `{}` for empty-body actions) and return structured errors in the form:

```json
{
  "error": {
    "code": "digest_mismatch",
    "message": "Expected SHA-256 digest does not match bundle."
  }
}
```

## Core Endpoint Groups

- **Auth (`/api/v1/auth/status`, `/api/v1/auth/setup`, `/api/v1/auth/login`, `/api/v1/auth/logout`)**: session checks, initial setup (10-character minimum password), sign in, and sign out.
- **System (`/api/v1/system/status`, `/api/v1/system/summary`)**: Fulfillment capability discovery and redacted configuration status.
- **Library (`/api/v1/library`)**: list manga/comics/doujinshi works with page/chapter counts and canonical IDs, rescan library (`POST /api/v1/library/scan`), hydrate metadata (`POST /api/v1/library/{externalId}/actions/hydrate`), and re-inject `ComicInfo.xml` (`POST /api/v1/library/{externalId}/actions/reinject_comicinfo`).
- **Queue & Requests (`/api/v1/queue`, `/api/v1/requests`, `/api/v1/releases/search`)**: monitor pipeline jobs, cancel active requests (`DELETE /api/v1/requests/{id}`), and run interactive Prowlarr searches.
- **Extensions (`/api/v1/extensions`, `/api/v1/extensions/repos`)**: manage multi-ecosystem repositories (`aidoku`, `paperback`, `mangayomi`, `tachi`), sync, delete, install, approve with `expectedSha256`, or disable bundles through `UnisourceTrustGate`.
- **Settings (`/api/v1/settings`)**: read and update non-secret runtime preferences (`autoHydrateAniList`).
