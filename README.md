# iOS Super App

V1 is a native iPhone shell with a small Go backend. The canonical product contract is [docs/V1_SPEC.md](docs/V1_SPEC.md).

## Run the Go API

Put the verified staging `WORKOS_CLIENT_ID` and `WORKOS_API_KEY` in the ignored `.env` file. Docker Compose reads that file automatically. The API discovers the application's exact token issuer and signing-key URL from WorkOS using the client ID, rather than trusting copied issuer/JWKS strings. The API key stays server-side and is needed only to rotate WorkOS refresh tokens and to read the signed-in user's email; never include it in iOS configuration. Then run:

```sh
make up
make health
```

`make up` builds the Docker image, applies SQLite migrations to a persistent named volume, and starts the API at `127.0.0.1:8435`. `make health` checks both `/healthz` and `/readyz`. Point the Cloudflare Tunnel origin at `http://127.0.0.1:8435`. Use `make logs` to inspect API output and `make down` to stop it without deleting the database volume.

## iOS app configuration

The app reads two public values from its Info.plist: `APIHostname` (the API host, used as `https://<host>`) and `WorkOSClientID`. `ios/iossuperapp/Info.plist` holds them as `$(API_HOSTNAME)` and `$(WORKOS_CLIENT_ID)`, and Xcode fills them in at build time from the target's base xcconfig. While the backend runs only in staging, both the Debug and the Release configuration of the `iossuperapp` target use `ios/iossuperapp/Staging.xcconfig`, so a simulator run, a TestFlight archive, and an App Store archive all talk to staging. A configuration with no base xcconfig still compiles, but its build leaves both values empty and the app stops at launch (`AppConfiguration.value` calls `fatalError`); that is how ISA-66 shipped a Release config that could not run.

To check a Release build, run `bash ios/iossuperapp/scripts/check-release-config.sh <derived-data-path>`. It builds Release for the iOS Simulator and fails unless the built Info.plist has a non-empty `APIHostname` and `WorkOSClientID` with no `$(` left in either. Run it after any change to the build configurations or xcconfig files.

When the backend gets a production host, add `ios/iossuperapp/Production.xcconfig` with the production `API_HOSTNAME` and `WORKOS_CLIENT_ID` (public values only; never `WORKOS_API_KEY`), add it to the project (in Xcode, drag it next to `Staging.xcconfig`, which also creates its file and group entries), and in the project's Info tab set it as the `iossuperapp` target's base configuration for Release. Debug keeps `Staging.xcconfig`. If a separate staging archive is still needed then, duplicate the Release configuration as `Staging-Release`, keep `Staging.xcconfig` on it, and pick it in a separate scheme. Rerun the check script afterwards.

## ISA-13 Go API

The first backend slice validates a WorkOS AuthKit session access token and registers an account-scoped app installation. It does not handle WorkOS sign-in, local workspaces, app PINs, or recovery. The server stores no bearer token, password, PIN, or module data. The `device_id` it returns is a server record identifier, not proof of a particular physical iPhone or an authorization credential.

Set `DATABASE_PATH`, `WORKOS_CLIENT_ID`, and `WORKOS_API_KEY` in the process environment. At startup, the API reads the issuer and JWKS URL from the application's [WorkOS OIDC discovery document](https://workos.com/docs/cli/emulate#oidc-discovery). The AuthKit session issuer includes a `/user_management/<client-id>` path; the bare `https://api.workos.com` origin is not its issuer. In a multi-application WorkOS environment, [the issuer may refer to the default application](https://workos.com/docs/authkit/applications#access-token-claims), while the JWT's `client_id` identifies the current application. Discovery is bound to WorkOS's HTTPS origin and the configured application's JWKS endpoint, and fails closed if unavailable or malformed. The API key is used only for server-side refresh, the bootstrap's email lookup, and the logout's session revoke, not JWT verification. Do not commit real configuration or credentials.

```sh
DATABASE_PATH=/tmp/ios-super-app.sqlite go run ./cmd/migrate
DATABASE_PATH=/tmp/ios-super-app.sqlite WORKOS_CLIENT_ID=client_your_staging_id WORKOS_API_KEY=sk_your_local_secret LISTEN_ADDR=127.0.0.1:8435 go run ./cmd/api
go test ./...
go vet ./...
go build ./...
```

Run migration explicitly before starting the API; startup never changes the schema. `/healthz` reports process health and `/readyz` verifies database readiness. The host default is `127.0.0.1:8435`; point a local Cloudflare Tunnel origin at `http://127.0.0.1:8435`. Check whether port 8435 is free before starting; use another `LISTEN_ADDR` if occupied. The Dockerfile builds the `api`, `migrate`, and `admin` commands with CGO for GORM's official SQLite driver; the API image must run `migrate` separately against the same persistent `/data` volume before its normal entrypoint.

`POST /v1/device/bootstrap` accepts `Authorization: Bearer <access token>` and JSON like `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`. The app must generate and persist a cryptographically random, canonical 26-character ULID before its first request; a retry for the same WorkOS user and installation returns the original server device ID. Client ULIDs are case-insensitive and normalized to uppercase. The server-generated `device_id` and `request_id` are also ULIDs. All IDs remain SQLite `TEXT`, with no schema migration required for the format change. Device details are untrusted metadata, kept deliberately limited to avoid hardware fingerprinting. The API always uses `{"data":...,"meta":{"request_id":"..."}}` on success and `{"error":{"code":"...","message":"..."},"meta":{"request_id":"..."}}` on failure. The HTTP status is authoritative, and `X-Request-ID` matches `meta.request_id`. A successful bootstrap returns `account_id`, `device_id`, and, when available, `email`: the API reads it from the WorkOS User Management API (`GET /user_management/users/<id>`) with the server-only key, for the user ID of the verified token, and never from anything the client sends. A failed lookup leaves `email` out without failing the bootstrap. The iOS app uses it only as a display label (picker, Settings).

`POST /v1/auth/refresh` accepts JSON `{"refresh_token":"..."}` over HTTPS. The API exchanges it with WorkOS using the server-only API key and returns rotated `access_token` and `refresh_token` in the same success envelope. Invalid refresh credentials return 401; upstream failure returns 503. The client must replace its Keychain pair on every successful rotation. Never log or persist the raw token on the server, and do not cache a successful refresh response.

`POST /v1/auth/logout` (ISA-44) accepts `Authorization: Bearer <access token>` and `{"installation_id":"..."}`. It stamps that installation's `signed_out_at` (the next bootstrap clears it), a best-effort diagnostic that nothing decides from: a revoked session's access token stays valid until it expires, so a request in flight during sign-out can bootstrap afterwards and clear the stamp, and bootstrap must stay the way to sign in again. Then it revokes the token's WorkOS session with the server-only key through [`POST /user_management/sessions/revoke`](https://workos.com/docs/reference/authkit/session/revoke), using the token's [`sid` claim](https://workos.com/docs/reference/authkit/session-tokens/access-token). It is best effort and idempotent: a verified request returns 200 `{"signed_out":true,"session_revoked":<bool>}` even when WorkOS could not revoke the session (an outage, or a session already over), and a repeat keeps the first stamp. An installation the account never bootstrapped has nothing to stamp, but its session is still revoked. The revoke runs detached from the request with its own five-second limit, so an app that stops waiting does not cancel it. Errors: 401 `unauthorized`, 400 `invalid_request`, 413 `payload_too_large`, 415 `unsupported_media_type`, 503 `service_unavailable` (token verification unavailable), and 500 `internal_error` when the stamp could not be written (the revoke is still attempted). Logs carry only the outcome, the revoke's failure reason (`invalid_session_id`, `timeout`, `transport`, or `status`), and WorkOS's HTTP status, never the token, session ID, user ID, or installation ID. The iOS app calls it on a sign-out the person chose (keeping or erasing data), waits at most three seconds, and signs out whatever the answer. Because it is best effort, nothing may be revoked at all: if verifying the token needs a cold or slow fetch of WorkOS's signing keys that runs past the app's three seconds, the app has already given up, and a request that never arrives revokes nothing (the session then ends when its refresh token does, since the app has forgotten it). There is no per-account limit on logout calls yet: someone holding a valid access token can repeat them until it expires, each making one WorkOS call, the same exposure as the bootstrap's email lookup.

The backend accepts only a WorkOS-signed user session token with the discovered issuer and configured client ID, valid timestamps, and a session ID. The WorkOS session-token example does not include `aud`, so this slice does not require it. JWKS keys are cached for five minutes, so a newly rotated signing key can be rejected until refresh. A real staging sign-in and iPhone demonstration are part of ISA-14 verification.

## Forgot PIN (ISA-39, ISA-64)

Two routes let a signed-in user prove, with a six-digit code from the operator, that they may replace the iOS app's local PIN. There is no email provider: in V1 the operator issues each code with the `admin` command and gives it to the person (in person, by phone, or by message), in every environment. Both routes require `Authorization: Bearer <access token>` and an `installation_id` already bound to that account by `/v1/device/bootstrap`; otherwise they return 401 `unauthorized` or 403 `installation_not_bound`. Responses use the common envelope and `Cache-Control: no-store`.

- `POST /v1/pin-recovery/start` with `{"installation_id":"..."}` records a pending challenge for the verified user and that installation and returns `{"challenge_id":"<ULID>","expires_at":"<RFC3339>"}`. It sends nothing. The challenge starts with a random verifier that no code matches, so no code works until the operator issues one. A new start voids older unused challenges for the same account and installation. Errors: 429 `recovery_rate_limited` with `Retry-After` (at most three starts per account per rolling hour and six per rolling 24 hours; `Retry-After` waits for the later limit).
- `POST /v1/pin-recovery/verify` with `{"installation_id":"...","challenge_id":"...","code":"042917"}` returns `{"verified":true}` once. A code is valid for ten minutes and five attempts, counting the right one. Errors: 422 `recovery_invalid_code`, 410 `recovery_attempts_exhausted` (also returned for the fifth wrong code), 410 `recovery_expired`, 404 `recovery_no_challenge` (unknown, already used, replaced, or another account's code). A malformed body is 400 `invalid_request` and does not spend an attempt. Success is the whole result: there is no second reset token.

The server stores only `HMAC-SHA256(key, challenge_id ":" code)`, never the code. Each verify spends its attempt in one `UPDATE ... RETURNING` before the code is compared in constant time, and consumption is a conditional `UPDATE`, so concurrent requests cannot exceed five attempts or use a code twice. Logs record only the request ID, route, and outcome (plus the error's Go type for a 500), never the code, verifier, key, or error message. Each start also deletes up to 100 challenges older than seven days; the retention is longer than the 24-hour window the limits count.

### Issuing a code

When the person taps Request on the phone, find their challenge and issue a code:

```sh
make recovery-pending                  # account, installation, age, attempts of every active challenge
make recovery-code                     # issues for the only account with a pending challenge
make recovery-code USER=user_01ABC...  # issues for that account when several are pending
make recovery-code USER=user_01ABC... INSTALLATION=01ARZ...  # picks the device when the account has two pending
```

These run `docker compose run --rm admin recovery pending` and `... recovery issue [--user user_...] [--installation ...]` against the same `/data` volume as the running api, which is safe: the admin uses the same single-connection SQLite handle with a busy timeout. On a server without make, run those `docker compose` commands from the checkout. Without Docker, run `DATABASE_PATH=/path/to/app.sqlite go run ./cmd/admin recovery issue --user user_...`.

`issue` takes the one active challenge that matches, generates a fresh code, replaces the stored verifier, resets the attempts to zero, and keeps the challenge's original expiry. It prints exactly one line to stdout, `Code 123456 for user_... on installation 01ARZ..., requested 2m10s ago, expires HH:MM UTC`; check the installation and age against the device that just asked. The code appears nowhere else: not in the database, the api logs, the admin's own error output, or a Docker log (the `admin` service uses `logging: none`). Issuing again replaces the earlier code, even for a verify already in flight. It never creates a challenge, and it refuses when nothing matches (none started, expired, used, or replaced). It refuses and prints the list when the match spans more than one account (pass `--user`) or more than one installation of the account, for example a second signed-in iPhone (pass `--installation`). Give the code to the person only after you are satisfied they own the account; the code is what authorizes the PIN replacement.

| Variable | Meaning |
| --- | --- |
| `RECOVERY_DELIVERY` | `manual` turns both routes on in every environment (the compose default). Empty leaves them off (503 `recovery_unavailable`). |
| `RECOVERY_CODE_KEY` | Optional base64 key (at least 32 bytes) that overrides the key file, for tests. A deployment that sets it must set the same value for both the api and the admin, or issued codes never verify; compose sets it for neither. |

The HMAC key lives in `recovery.key` beside the database (`/data/recovery.key` in the volume), mode 0600. The api creates it on its first start with recovery on and reuses it afterwards; the admin only reads it and fails with a clear message when it is missing. Deleting the file invalidates every pending challenge's issued code, nothing else.
