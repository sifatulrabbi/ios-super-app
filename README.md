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
