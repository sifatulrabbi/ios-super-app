# iOS Super App

V1 is a native iPhone shell with a small Go backend. The canonical product contract is [docs/V1_SPEC.md](docs/V1_SPEC.md).

## Run the Go API

Put the verified staging `WORKOS_CLIENT_ID` and `WORKOS_API_KEY` in the ignored `.env` file. Docker Compose reads that file automatically. The API discovers the application's exact token issuer and signing-key URL from WorkOS using the client ID, rather than trusting copied issuer/JWKS strings. The API key stays server-side and is needed only to rotate WorkOS refresh tokens and to read the signed-in user's email; never include it in iOS configuration. Then run:

```sh
make deploy
make health
```

`make deploy` (`make up` is the same) builds the Docker image, backs up the data volume, applies SQLite migrations to it, and starts the API at `127.0.0.1:8435`, waiting until its healthcheck passes. `make health` checks both `/healthz` and `/readyz`. Point the Cloudflare Tunnel origin at `http://127.0.0.1:8435`. Use `make logs` to inspect API output and `make down` to stop it without deleting the database volume. The [Server runbook](#server-runbook) covers running it on a server, backups, updates, and rollback.

## Server runbook

The API runs on one server with Docker Compose, bound to `127.0.0.1:8435` only, with a Cloudflare Tunnel (or any reverse proxy) in front. All state lives in the `api_data` Docker volume: `app.sqlite` and `recovery.key`.

### Prerequisites on a fresh Linux server

Install Docker Engine and the Compose v2 plugin from Docker's own apt repository, following [Install Docker Engine on Debian](https://docs.docker.com/engine/install/debian/) (or the [Ubuntu](https://docs.docker.com/engine/install/ubuntu/) page). Debian's and Ubuntu's own `docker.io` package does not include `docker compose` v2. On Debian:

```sh
sudo apt-get update && sudo apt-get install -y ca-certificates curl git make
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt-get update && sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker "$USER"
```

Log out and back in so the `docker` group applies, then check `docker compose version`. The engine must be 25 or newer: the healthcheck uses `start_interval`, which older engines reject.

From here on, run everything as that normal user, never with `sudo`: `make backup` writes folders owned by whoever runs it, so `sudo` leaves root-owned backups the user cannot copy, and git refuses a checkout owned by another user ("detected dubious ownership"). Membership in the `docker` group is equivalent to root on that machine, so give it only to the account that runs the API.

Install `cloudflared` too if the server reaches the internet through a Cloudflare Tunnel.

### First setup

1. Clone the repository into your home folder, so the checkout is `~/ios-super-app` (the paths below assume it). It is private, so give the server a read-only deploy key: run `ssh-keygen -t ed25519 -f ~/.ssh/ios-super-app-deploy -N ''`, add `~/.ssh/ios-super-app-deploy.pub` under the repository's Settings → Deploy keys (leave write access off), then run `cd ~ && git clone -c core.sshCommand='ssh -i ~/.ssh/ios-super-app-deploy' git@github.com:sifatulrabbi/ios-super-app.git ~/ios-super-app && cd ~/ios-super-app`. The `-c` setting stays in the checkout's config, so a later `git pull` uses the same key.
2. Create `.env` in the checkout (mode 0600; it is ignored by git and by the Docker build) with `COMPOSE_PROJECT_NAME=ios-super-app`, `WORKOS_CLIENT_ID=client_...` and `WORKOS_API_KEY=sk_...`. The project name pins the volume (`ios-super-app_api_data`) and the image names (`ios-super-app-api:*`), so renaming or moving the checkout folder cannot silently start a new, empty project. Set it in `.env` rather than as `name:` in `compose.yaml`, so a dry run can still pick another name. `RECOVERY_DELIVERY` defaults to `manual` (Forgot PIN on) and needs no line; set it empty only to turn Forgot PIN off. Nothing else is read: `APP_ENV`, `RECOVERY_EMAIL_SENDER`, `RECOVERY_CODE_KEY`, `WORKOS_ISSUER`, and `WORKOS_JWKS_URL` in an older `.env` are ignored by compose and can be deleted (leave `RECOVERY_CODE_KEY` out in particular: the key lives in the volume).
3. Check that port 8435 is free (`ss -ltn | grep 8435`). If it is not, put `API_PORT=<port>` in `.env` and use that port everywhere below; it stays bound to `127.0.0.1`.
4. Run `make deploy`. It builds `ios-super-app-api:<commit>`, migrates, starts the api, waits for the healthcheck, calls `make health`, and only then tags the build `:current`. On the first start the api creates `/data/recovery.key`.

Image names follow the compose project, which is `COMPOSE_PROJECT_NAME` from `.env` or else the checkout folder's name: `ios-super-app` uses `ios-super-app-api:*`. A second project on the same host (another folder, or `COMPOSE_PROJECT_NAME=...`) gets its own `<project>-api:current` and `:previous`, so it cannot replace the real ones. Set `IMAGE_REPO` only to override that.

### Moving from the MacBook

This carries over every account, installation, pending challenge, and the Forgot PIN key. Skipping it is also safe (see Backups), but every iPhone then bootstraps again and pending codes stop working.

1. On the server, finish First setup. Do not start its tunnel connector yet.
2. On the Mac, in the existing checkout: `git pull`, to get this Makefile. Do not deploy there. The running api keeps its `ios-super-app-api:local` image, `make backup` runs its copy in that image when there is no `:current`, and `make restore` migrates on the server.
3. On the Mac, stop serving: `make down`, then remove the Mac's tunnel connector with `sudo cloudflared service uninstall`. Only stopping it is not enough, because the launchd service starts it again at the next boot. From here the hostname is down until step 7, and nothing can write to the Mac's database anymore.
4. On the Mac, take the final backup: `make backup` (the api is not running, so it is not restarted). Note the `backups/api-<stamp>` folder it prints.
5. Copy it to the server with its permissions: on the server run `mkdir -p ~/ios-super-app/backups`, then on the Mac run `scp -rp backups/api-<stamp> <server>:ios-super-app/backups/`. Keep the Mac's copy too; it is your copy off the server.
6. On the server: `make restore BACKUP=backups/api-<stamp>`.
7. On the server, start the tunnel connector (next section), then run the off-network smoke test.

#### Backing out

If the server does not work and you want the Mac to serve again:

1. On the server, stop the tunnel connector (`sudo systemctl stop cloudflared`, or `sudo cloudflared service uninstall`).
2. On the Mac, start the api on the image it already has: `IMAGE_TAG=local make start` (plain `make start` needs a `:current` image, which the Mac does not have unless it was deployed), then `make health`.
3. On the Mac, install the connector again: `sudo cloudflared service install <token>`.

Anything written on the server since the move (new installations, sign-outs, Forgot PIN challenges) is lost, because the Mac still has the data from step 4. To keep it, run `make backup` on the server before step 1, copy that folder to the Mac, and `make restore` it there.

### Tunnel and hostname

Point the tunnel or reverse proxy at `http://127.0.0.1:8435`; TLS ends at Cloudflare or the proxy. With Cloudflare, install `cloudflared` on the server and run the tunnel there (for a dashboard-managed tunnel, `cloudflared service install <token>`). A tunnel with connectors on two machines splits traffic between them, which is why the Mac's connector is uninstalled first.

The iOS app reads its API host from `ios/iossuperapp/Staging.xcconfig` (`API_HOSTNAME`), currently `local-isa-api.sifatulrabbi.com`. Either keep that name and route it to the server's tunnel, so installed builds keep working with no rebuild, or use a new hostname, change `API_HOSTNAME` in `Staging.xcconfig`, and ship a new build; older builds then keep calling the old name.

### Backups

`make backup` stops the api, copies the whole volume into `backups/api-<stamp>/` (mode 0700; set `BACKUP_ROOT` to put it elsewhere), and starts the api again if it was running before; the stop lasts a few seconds. If the copy fails or is interrupted, it removes the partial folder and still starts the api again. `make deploy` takes one before every migration. A backup on the server's own disk does not survive losing that disk, so keep a copy off the server (for example `scp -rp` to another machine) and treat it as a secret, because `recovery.key` is.

- `app.sqlite` holds accounts, installations, and Forgot PIN challenges. No credential, PIN, or module data lives there. Losing it only makes every iPhone bootstrap again on its next request; nothing on the phones is lost.
- `recovery.key` is the HMAC key for Forgot PIN codes. Losing it voids the codes of pending challenges (the person taps Request again); the api creates a new key on its next start.

`make restore BACKUP=backups/api-<stamp>` stops the api once, saves the current volume to `backups/api-<stamp>-before-restore`, copies the backup into a staging folder inside the volume, checks that `app.sqlite` arrived, and only then swaps it in, migrates, and starts the api. A copy that fails leaves the volume as it was and starts the api again. If it stops during the swap itself, the swap may have finished, so it leaves the api stopped and asks you to check, then run `make migrate start`. If migrate or start fails after the swap, the api stays stopped; either fix the cause and run `make migrate start`, or put the old data back with `make restore BACKUP=backups/api-<stamp>-before-restore`. Every message names the `-before-restore` folder.

### Issuing a Forgot PIN code

Run `make recovery-pending` and `make recovery-code` (with `USER=` or `INSTALLATION=` when several are pending) from the checkout on the server, as described in [Issuing a code](#issuing-a-code).

### Updating

```sh
git pull
make deploy
```

`make deploy` builds first, so a failed build changes nothing. Then it backs up, migrates, starts the new build by its commit tag, and waits until it is healthy. Only then does the build become `:current` and the old `:current` become `:previous`. If the new build does not turn healthy, both tags stay as they were and the api goes back to `:current`. `make status` shows the containers and the commit behind `:current` and `:previous`. Each build also keeps its `ios-super-app-api:<commit>` tag; remove old ones now and then with `docker image rm ios-super-app-api:<commit>`.

Always update through `make`. Running `docker compose build` or `docker compose up --build` directly overwrites `:current` in place, leaves `:previous` alone, and skips the backup and the migration.

### Rollback

`make rollback` swaps `:current` and `:previous` and restarts the api; running it again rolls forward. It does not run migrations. Rolling the code back after a migration is safe because every migration only adds tables, indexes, or nullable (or defaulted) columns, with unique indexes only on tables the same migration creates, a rule `TestEveryMigrationIsAdditive` enforces (see `internal/migrate/sql/README.md`). The older build checks only for the migrations it knows and ignores what newer ones added, and the next `make deploy` finds them already applied. Restore a backup only when the data itself is wrong.

### Off-network smoke test

After the first deploy and after a hostname change, with the MacBook off or off the network:

1. From a phone on cellular or another network: `https://<hostname>/healthz` and `https://<hostname>/readyz` both answer `{"data":{"status":"ok"},...}`.
2. On the iPhone: sign in with WorkOS; the app bootstraps and shows the account.
3. Background and reopen the app; the session check passes with no new sign-in.
4. Sign out, then sign in again.
5. Forgot PIN: tap Request on the phone, run `make recovery-code` on the server, enter the code, and set a new PIN.
6. On the server, `make logs` shows those requests by path, and `make status` shows the api as healthy.

## Terminal host

The app's Terminal module shows a shell that runs in its own Docker container on the Mac, separate from the API. In that shell an AI agent (opencode is preinstalled) controls the app through the `superapp` command, whose calls travel back over the same WebSocket. `superapp help` lists the commands.

```sh
make terminal-token        # creates .env.terminal (0600) with a new token, once; prints no secret
$EDITOR .env.terminal      # set OPENROUTER_API_KEY
make terminal-up           # builds, starts, and waits until it is healthy
make terminal-show-token   # prints the token to paste into the app
make terminal-logs
make terminal-down         # stops it; the home folder stays in its volume
```

- **Simulator:** `ws://127.0.0.1:8436/v1/terminal`.
- **iPhone:** add a route to `http://127.0.0.1:8436` in the Cloudflare Tunnel and use `wss://<hostname>/v1/terminal`. Or set `TERMINAL_BIND` in `.env.terminal` to another address of the Mac, such as its Tailscale IP; that connection is a plain `ws://`, so use only an address that encrypts by itself, like Tailscale's: on a LAN address the token travels in the clear. `TERMINAL_PORT` changes the port.
- Whoever has the token gets a shell in the container and, while the app is connected, control of its browser. The token stays in `.env.terminal`: the container gets only its SHA-256, and `terminal-host` hides the copy that each connection brings. That keeps the token out of an agent's easy reach, not out of reach of hostile code, which runs as the same user as `terminal-host`.
- An agent that a web page has tricked can leak what is in the container, such as `OPENROUTER_API_KEY`, and can reach services on the Mac through `host.docker.internal`, including those that listen only on `127.0.0.1`.
- To replace the token, delete the `TERMINAL_TOKEN` line, then run `make terminal-token terminal-up`. After hostile code ran in the container, also delete the home volume (`docker volume rm ios-super-app-terminal_home` after `make terminal-down`), because what it left there stays.

The shell is a tmux session, so it and a running agent survive a lost connection. They end when the container is replaced, which `make terminal-up` does after a change to the code or to `.env.terminal`. Everything in `/home/agent` survives that too: installed agents, logins, shell history, and `~/workspace`. The first start puts opencode's settings and the agents' instructions there and never overwrites a file that exists, so an update of those reaches an existing volume only after you delete the old file.

Other agents install without root and find the same instructions: `npm i -g @anthropic-ai/claude-code` or `npm i -g @openai/codex`. opencode's version is pinned in `Dockerfile.terminal`.

## iOS app configuration

The app reads two public values from its Info.plist: `APIHostname` (the API host, used as `https://<host>`) and `WorkOSClientID`. `ios/iossuperapp/Info.plist` holds them as `$(API_HOSTNAME)` and `$(WORKOS_CLIENT_ID)`, and Xcode fills them in at build time from the target's base xcconfig. While the backend runs only in staging, both the Debug and the Release configuration of the `iossuperapp` target use `ios/iossuperapp/Staging.xcconfig`, so a simulator run, a TestFlight archive, and an App Store archive all talk to staging. A configuration with no base xcconfig still compiles, but its build leaves both values empty and the app stops at launch (`AppConfiguration.value` calls `fatalError`); that is how ISA-66 shipped a Release config that could not run.

To check a Release build, run `bash ios/iossuperapp/scripts/check-release-config.sh <derived-data-path>`. It builds Release for the iOS Simulator and fails unless the built Info.plist has a non-empty `APIHostname` and `WorkOSClientID` with no `$(` left in either. Run it after any change to the build configurations or xcconfig files.

The Terminal's emulator, SwiftTerm, has a build plugin. Xcode asks once to trust it; pass `-skipPackagePluginValidation` to `xcodebuild` on the command line. The flag covers every package, so read the plugin again before you raise SwiftTerm's pinned version.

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
