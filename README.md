# iOS Super App

V1 is a native iPhone shell with a small Go backend. The canonical product contract is [docs/V1_SPEC.md](docs/V1_SPEC.md).

## Run the Go API

Put the verified staging `WORKOS_CLIENT_ID` and `WORKOS_API_KEY` in the ignored `.env` file. Docker Compose reads that file automatically. The API discovers the application's exact token issuer and signing-key URL from WorkOS using the client ID, rather than trusting copied issuer/JWKS strings. The API key stays server-side and is needed only to rotate WorkOS refresh tokens and to read the signed-in user's email; never include it in iOS configuration. Then run:

```sh
make up
make health
```

`make up` builds the Docker image, applies SQLite migrations to a persistent named volume, and starts the API at `127.0.0.1:8435`. `make health` checks both `/healthz` and `/readyz`. Point the Cloudflare Tunnel origin at `http://127.0.0.1:8435`. Use `make logs` to inspect API output and `make down` to stop it without deleting the database volume.

## ISA-13 Go API

The first backend slice validates a WorkOS AuthKit session access token and registers an account-scoped app installation. It does not handle WorkOS sign-in, local workspaces, app PINs, or recovery. The server stores no bearer token, password, PIN, or module data. The `device_id` it returns is a server record identifier, not proof of a particular physical iPhone or an authorization credential.

Set `DATABASE_PATH`, `WORKOS_CLIENT_ID`, and `WORKOS_API_KEY` in the process environment. At startup, the API reads the issuer and JWKS URL from the application's [WorkOS OIDC discovery document](https://workos.com/docs/cli/emulate#oidc-discovery). The AuthKit session issuer includes a `/user_management/<client-id>` path; the bare `https://api.workos.com` origin is not its issuer. In a multi-application WorkOS environment, [the issuer may refer to the default application](https://workos.com/docs/authkit/applications#access-token-claims), while the JWT's `client_id` identifies the current application. Discovery is bound to WorkOS's HTTPS origin and the configured application's JWKS endpoint, and fails closed if unavailable or malformed. The API key is used only for server-side refresh and the bootstrap's email lookup, not JWT verification. Do not commit real configuration or credentials.

```sh
DATABASE_PATH=/tmp/ios-super-app.sqlite go run ./cmd/migrate
DATABASE_PATH=/tmp/ios-super-app.sqlite WORKOS_CLIENT_ID=client_your_staging_id WORKOS_API_KEY=sk_your_local_secret LISTEN_ADDR=127.0.0.1:8435 go run ./cmd/api
go test ./...
go vet ./...
go build ./...
```

Run migration explicitly before starting the API; startup never changes the schema. `/healthz` reports process health and `/readyz` verifies database readiness. The host default is `127.0.0.1:8435`; point a local Cloudflare Tunnel origin at `http://127.0.0.1:8435`. Check whether port 8435 is free before starting; use another `LISTEN_ADDR` if occupied. The Dockerfile builds both commands with CGO for GORM's official SQLite driver; the API image must run `migrate` separately against the same persistent `/data` volume before its normal entrypoint.

`POST /v1/device/bootstrap` accepts `Authorization: Bearer <access token>` and JSON like `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`. The app must generate and persist a cryptographically random, canonical 26-character ULID before its first request; a retry for the same WorkOS user and installation returns the original server device ID. Client ULIDs are case-insensitive and normalized to uppercase. The server-generated `device_id` and `request_id` are also ULIDs. All IDs remain SQLite `TEXT`, with no schema migration required for the format change. Device details are untrusted metadata, kept deliberately limited to avoid hardware fingerprinting. The API always uses `{"data":...,"meta":{"request_id":"..."}}` on success and `{"error":{"code":"...","message":"..."},"meta":{"request_id":"..."}}` on failure. The HTTP status is authoritative, and `X-Request-ID` matches `meta.request_id`. A successful bootstrap returns `account_id`, `device_id`, and, when available, `email`: the API reads it from the WorkOS User Management API (`GET /user_management/users/<id>`) with the server-only key, for the user ID of the verified token, and never from anything the client sends. A failed lookup leaves `email` out without failing the bootstrap. The iOS app uses it only as a display label (picker, Settings).

`POST /v1/auth/refresh` accepts JSON `{"refresh_token":"..."}` over HTTPS. The API exchanges it with WorkOS using the server-only API key and returns rotated `access_token` and `refresh_token` in the same success envelope. Invalid refresh credentials return 401; upstream failure returns 503. The client must replace its Keychain pair on every successful rotation. Never log or persist the raw token on the server, and do not cache a successful refresh response.

The backend accepts only a WorkOS-signed user session token with the discovered issuer and configured client ID, valid timestamps, and a session ID. The WorkOS session-token example does not include `aud`, so this slice does not require it. JWKS keys are cached for five minutes, so a newly rotated signing key can be rejected until refresh. A real staging sign-in and iPhone demonstration are part of ISA-14 verification.

## Forgot PIN (ISA-39)

Two routes let a signed-in user prove they still control the account email before the iOS app replaces its local PIN. Both require `Authorization: Bearer <access token>` and an `installation_id` already bound to that account by `/v1/device/bootstrap`; otherwise they return 401 `unauthorized` or 403 `installation_not_bound`. Responses use the common envelope and `Cache-Control: no-store`.

- `POST /v1/pin-recovery/start` with `{"installation_id":"..."}` reads the account email from WorkOS for the verified user (never from the client) and requires WorkOS to report `email_verified: true`, sends a six-digit code, and returns `{"challenge_id":"<ULID>","expires_at":"<RFC3339>"}`. A new code voids older unused codes for the same account and installation. Errors: 429 `recovery_rate_limited` with `Retry-After` (at most three starts per account per rolling hour and six per rolling 24 hours; `Retry-After` waits for the later limit), 503 `recovery_email_unavailable` (lookup failed or the email is unverified; nothing is created or counted), 503 `recovery_delivery_failed` (the code is voided but still counts toward the limit, because the provider may have delivered it).
- `POST /v1/pin-recovery/verify` with `{"installation_id":"...","challenge_id":"...","code":"042917"}` returns `{"verified":true}` once. A code is valid for ten minutes and five attempts, counting the right one. Errors: 422 `recovery_invalid_code`, 410 `recovery_attempts_exhausted` (also returned for the fifth wrong code), 410 `recovery_expired`, 404 `recovery_no_challenge` (unknown, already used, replaced, or another account's code). A malformed body is 400 `invalid_request` and does not spend an attempt. Success is the whole result: there is no second reset token.

The server stores only `HMAC-SHA256(RECOVERY_CODE_KEY, challenge_id ":" code)`, never the code. Each verify spends its attempt in one `UPDATE ... RETURNING` before the code is compared in constant time, and consumption is a conditional `UPDATE`, so concurrent requests cannot exceed five attempts or use a code twice. Logs record only the request ID, route, and outcome (plus the error's Go type for a 500), never the code, email, verifier, key, or error message. Each start also deletes up to 100 challenges older than seven days; the retention is longer than the 24-hour window the limits count.

The bootstrap `email` stays a display label and is returned even when WorkOS has not verified it: it grants nothing and appears only on the user's own device. Recovery is the only path that sends to the address, so only recovery requires verification.

| Variable | Meaning |
| --- | --- |
| `APP_ENV` | `production` (default) or `development`. |
| `RECOVERY_EMAIL_SENDER` | Empty leaves both routes off (503 `recovery_unavailable`). `log` prints codes to stderr and is refused at startup unless `APP_ENV=development`. |
| `RECOVERY_CODE_KEY` | Base64 of at least 32 random bytes, e.g. `openssl rand -base64 32`. Required whenever recovery is on outside development; in development a missing key becomes a per-process key, so codes do not survive a restart. |

A real email provider is pending Sifatul's choice, so recovery is off in production until one is added behind the `recovery.EmailSender` interface. For local testing set `APP_ENV=development` and `RECOVERY_EMAIL_SENDER=log`, then read the code from the API's stderr.
