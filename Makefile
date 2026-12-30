# Build, deploy, back up and roll back the Go API with Docker Compose. The README's "Server runbook" explains
# each target. Every image is IMAGE_REPO:<git sha>; :current is the last build that deployed healthy and
# :previous the one before it, so a rollback is a retag plus a restart.
SHELL := /bin/bash

COMPOSE := docker compose
BACKUP_ROOT ?= $(CURDIR)/backups
# The tag of a new build: the commit, plus -dirty when the checkout has changes, untracked files included
# (ignored files such as .env and backups/ do not count). Evaluated once and exported, so sub-makes agree.
GIT_SHA := $(or $(GIT_SHA),$(shell git rev-parse --short=12 HEAD 2>/dev/null)$(shell test -z "$$(git status --porcelain 2>/dev/null)" || echo -dirty))
export GIT_SHA
# The image repository, read from compose so it follows the project: "<compose project>-api" unless
# IMAGE_REPO is set. Read once and exported, so sub-makes and compose agree.
ifndef IMAGE_REPO
IMAGE_REPO := $(shell IMAGE_TAG=probe $(COMPOSE) config --images 2>/dev/null | head -n 1 | sed 's/:probe$$//')
endif
export IMAGE_REPO
# API_PORT is compose's alone (environment or .env); `make health` asks compose for the bound port.

CURRENT = $(IMAGE_REPO):current
PREVIOUS = $(IMAGE_REPO):previous
STAMP := $(shell date +%Y%m%d-%H%M%S)
HOST_IDS := $(shell id -u):$(shell id -g)

# Backup and restore copy files with a shell from one of our own images: BACKUP_IMAGE_TAG when given (deploy
# passes its fresh build), else :current, else :local (the only tag a checkout from before ISA-65 has).
BACKUP_IMAGE_TAG ?=
PICK_IMAGE = tag="$(BACKUP_IMAGE_TAG)"; \
	if [ -z "$$tag" ]; then for t in current local; do \
		if docker image inspect $(IMAGE_REPO):$$t >/dev/null 2>&1; then tag=$$t; break; fi; \
	done; fi; \
	test -n "$$tag" || { echo "No $(IMAGE_REPO):current or :local image to copy files with; pass BACKUP_IMAGE_TAG=<tag>." >&2; exit 1; };
# Sets was_running when the api is really serving, so backup and restore start it again only then. A container
# in a restart loop shows "running" for a moment between crashes, so running counts only when it is healthy
# or has never restarted.
WAS_RUNNING = was_running=; id=$$($(COMPOSE) ps --all --quiet api); \
	if [ -n "$$id" ]; then \
		read -r st hl rc <<< "$$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.RestartCount}}' $$id)"; \
		if [ "$$st" = running ] && { [ "$$hl" = healthy ] || [ "$$rc" = 0 ]; }; then was_running=1; fi; \
	fi;
# Runs a root shell with the data volume at /data and $$1 at /backup: copy_run <host dir> <script>.
COPY_RUN = copy_run() { IMAGE_TAG=$$tag $(COMPOSE) run --rm -T --no-deps --user root --entrypoint sh --volume "$$1" migrate -c "$$2"; };
# Copies the volume into /backup. A volume with only recovery.key is still worth keeping.
COPY_OUT = set -e; \
	if [ ! -e /data/app.sqlite ] && [ ! -e /data/recovery.key ]; then echo "The volume has no app.sqlite or recovery.key; nothing to back up."; exit 0; fi; \
	cp -a /data/. /backup/; chown -R $(HOST_IDS) /backup; chmod 700 /backup
# Copies /backup into /data/.restore-new and checks that app.sqlite arrived as a real file; a failure up to
# there leaves the live files untouched. Then it moves the live files aside into /data/.restore-old, moves the
# new ones in, and deletes the old ones last, so the data is never only half there. It runs in one of our own
# images (PICK_IMAGE), which has the api's `app` user and group.
# Exit 3 means it stopped before touching the live files.
SWAP_IN = set -e; new=/data/.restore-new; old=/data/.restore-old; rm -rf $$new $$old; trap "rm -rf $$new" EXIT; \
	mkdir $$new; cp -a /backup/. $$new/ || exit 3; \
	test -f $$new/app.sqlite || { echo "app.sqlite did not arrive as a regular file; the volume is unchanged." >&2; exit 3; }; \
	chown -R app:app $$new; mkdir $$old; \
	find /data -mindepth 1 -maxdepth 1 ! -name .restore-new ! -name .restore-old -exec mv -t $$old {} +; \
	find $$new -mindepth 1 -maxdepth 1 -exec mv -t /data {} +; \
	rm -rf $$old

.PHONY: deploy up build backup promote migrate start rollback restore down logs status health need-repo recovery-pending recovery-code terminal-up terminal-down terminal-logs terminal-token terminal-show-token verify verify-go verify-modulekit

need-repo:
	@test -n "$(IMAGE_REPO)" || { echo "Could not read the image name from compose; does .env set WORKOS_CLIENT_ID and WORKOS_API_KEY?" >&2; exit 1; }

# Build first, so a failed build touches nothing. Back up, then migrate and start the new build by its commit
# tag. Only when it is healthy does it become :current (and the old :current :previous); when it is not, the
# tags stay as they were and the api goes back to :current. With no :current (a first deploy) there is nothing
# known-good to go back to, so it says so.
deploy: need-repo build
	$(MAKE) --no-print-directory backup BACKUP_IMAGE_TAG=$(GIT_SHA)
	@if IMAGE_TAG=$(GIT_SHA) $(MAKE) --no-print-directory migrate start health; then \
		$(MAKE) --no-print-directory promote GIT_SHA=$(GIT_SHA); \
	else \
		echo "Deploy of $(GIT_SHA) failed; $(CURRENT) and $(PREVIOUS) are unchanged." >&2; \
		if docker image inspect $(CURRENT) >/dev/null 2>&1; then \
			echo "Going back to $(CURRENT)." >&2; \
			$(MAKE) --no-print-directory start || true; \
		else \
			echo "There is no $(CURRENT), so the api is down. Start a known-good image with 'IMAGE_TAG=<tag> make start' ('local' on a checkout from before ISA-65)." >&2; \
		fi; \
		exit 1; \
	fi

# Kept for the old habit; same as deploy.
up: deploy

build: need-repo
	@test -n "$(GIT_SHA)" || { echo "No git commit found; run from a git checkout or pass GIT_SHA=..." >&2; exit 1; }
	IMAGE_TAG=$(GIT_SHA) $(COMPOSE) build api

# Point :current at a build that deployed healthy; the old :current becomes :previous. Promoting the build that
# is already :current keeps :previous as it was, so a rollback target is never lost to a repeat deploy.
promote: need-repo
	@set -e; \
	new=$$(docker image inspect --format '{{.Id}}' $(IMAGE_REPO):$(GIT_SHA)); \
	if cur=$$(docker image inspect --format '{{.Id}}' $(CURRENT) 2>/dev/null) && [ "$$cur" != "$$new" ]; then \
		docker tag $(CURRENT) $(PREVIOUS); \
	fi; \
	docker tag $(IMAGE_REPO):$(GIT_SHA) $(CURRENT); \
	echo "current is now $(IMAGE_REPO):$(GIT_SHA)"

# Migrations are additive (internal/migrate/sql/README.md) and idempotent; the api never migrates on its own.
migrate:
	$(COMPOSE) run --rm -T migrate

# Start or recreate the api (on :current unless IMAGE_TAG is set) and wait until its healthcheck passes.
start:
	@$(COMPOSE) up --detach --no-build --wait --wait-timeout 120 api || { echo "api did not turn healthy: check 'make logs'." >&2; exit 1; }

# Swap :current and :previous and restart. Running it again undoes it. It does not run migrations: the older
# build ignores the tables and columns that newer migrations added.
rollback: need-repo
	@set -e; \
	docker image inspect $(PREVIOUS) >/dev/null 2>&1 || { echo "No $(PREVIOUS) image to roll back to." >&2; exit 1; }; \
	cur=$$(docker image inspect --format '{{.Id}}' $(CURRENT)); \
	docker tag $(PREVIOUS) $(CURRENT); \
	docker tag $$cur $(PREVIOUS); \
	echo "current is now $$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' $(CURRENT))"
	$(MAKE) --no-print-directory start
	$(MAKE) --no-print-directory health

# Stop the api, copy the whole data volume (app.sqlite and recovery.key) into BACKUP_ROOT/api-<stamp> (0700,
# because recovery.key is a secret), and start the api again only if it was serving before (WAS_RUNNING). It
# always stops the api, which also catches one in a restart loop. The trap restarts it and removes the partial
# folder on any failure or interrupt.
backup: need-repo
	@set -e; $(PICK_IMAGE) $(COPY_RUN) \
	dir="$(BACKUP_ROOT)/api-$(STAMP)"; \
	mkdir -p "$(BACKUP_ROOT)"; mkdir "$$dir"; chmod 700 "$$dir"; \
	$(WAS_RUNNING) finished=; \
	cleanup() { \
		if [ -z "$$finished" ]; then rm -rf "$$dir"; echo "Backup failed or was interrupted; removed $$dir." >&2; fi; \
		if [ -n "$$was_running" ]; then $(COMPOSE) start api; fi; \
	}; \
	trap cleanup EXIT; trap 'exit 130' INT TERM; \
	$(COMPOSE) stop api; \
	copy_run "$$dir:/backup" '$(COPY_OUT)'; \
	if [ -z "$$(ls -A "$$dir")" ]; then rmdir "$$dir"; else echo "Backed up to $$dir:"; ls -l "$$dir"; fi; \
	if [ -z "$$was_running" ] && { [ "$$st" = restarting ] || [ "$$st" = running ]; }; then \
		echo "The api was not serving (restart loop), so it is left stopped; fix it, then run 'make start'."; \
	fi; \
	finished=1

# Replace the volume's contents with BACKUP (a folder made by `make backup`). It stops the api once, backs up
# the current volume to BACKUP_ROOT/api-<stamp>-before-restore, swaps the backup in, migrates (an older backup
# may predate a migration) and starts. What a failure leaves depends on the phase:
#   copy   before the swap (including a copy SWAP_IN rejects, exit 3): the volume is unchanged and the api is
#          started again if it was serving
#   swap   interrupted or failed while swapping: the swap may have finished, so the api stays stopped and the
#          operator checks, then runs `make migrate start`
#   start  the swap finished but migrate or start failed: the api is stopped; the old volume is in the safety copy
restore: need-repo
	@set -e; \
	test -n "$(BACKUP)" || { echo "Usage: make restore BACKUP=backups/api-YYYYMMDD-HHMMSS" >&2; exit 1; }; \
	src=$$(cd "$(BACKUP)" && pwd); \
	test -f "$$src/app.sqlite" || { echo "$$src has no app.sqlite" >&2; exit 1; }; \
	$(PICK_IMAGE) $(COPY_RUN) \
	safety="$(BACKUP_ROOT)/api-$(STAMP)-before-restore"; \
	mkdir -p "$(BACKUP_ROOT)"; mkdir "$$safety"; chmod 700 "$$safety"; \
	$(WAS_RUNNING) phase=copy; \
	cleanup() { \
		saved="saved at $$safety"; [ -d "$$safety" ] || saved="not saved: the volume was empty before the restore"; \
		case "$$phase" in \
		done) ;; \
		swap) echo "Restore stopped during the swap; it may have finished. The api is left stopped: check the volume, then run 'make migrate start'. Previous volume $$saved." >&2 ;; \
		start) echo "The backup is in place, but migrate or start failed: api is stopped; previous volume $$saved." >&2 ;; \
		*) echo "Restore failed or was interrupted before the swap; the volume is unchanged. Previous volume $$saved." >&2; \
			[ ! -d "$$safety" ] || [ -n "$$(ls -A "$$safety")" ] || rmdir "$$safety"; \
			if [ -n "$$was_running" ]; then $(COMPOSE) start api; fi ;; \
		esac; \
	}; \
	trap cleanup EXIT; trap 'exit 130' INT TERM; \
	$(COMPOSE) stop api; \
	copy_run "$$safety:/backup" '$(COPY_OUT)'; \
	if [ -z "$$(ls -A "$$safety")" ]; then rmdir "$$safety"; else echo "Saved the current volume to $$safety"; fi; \
	phase=swap; \
	copy_run "$$src:/backup:ro" '$(SWAP_IN)' || { rc=$$?; if [ $$rc -eq 3 ]; then phase=copy; fi; exit $$rc; }; \
	phase=start; \
	echo "Restored $$src"; \
	$(MAKE) --no-print-directory migrate; \
	$(MAKE) --no-print-directory start; \
	phase=done

down:
	$(COMPOSE) down

logs:
	$(COMPOSE) logs --follow api

status: need-repo
	$(COMPOSE) ps
	@for tag in current previous; do \
		if info=$$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}} {{.Id}}' $(IMAGE_REPO):$$tag 2>/dev/null); then \
			printf '%-9s %s\n' "$$tag" "$$info"; \
		else \
			printf '%-9s none\n' "$$tag"; \
		fi; \
	done

health:
	@set -e; \
	addr=$$($(COMPOSE) port api 8435); \
	test -n "$$addr" || { echo "api is not running" >&2; exit 1; }; \
	for path in healthz readyz; do \
		echo "GET http://$$addr/$$path"; \
		curl --fail --show-error --silent "http://$$addr/$$path"; \
		printf '\n'; \
	done

# Forgot PIN, issued by the operator. USER counts only when given on the command line, because every shell
# already exports USER as the login name: `make recovery-code` alone issues for the one pending account.
# INSTALLATION picks the device when the account has challenges pending on more than one.
recovery-pending:
	docker compose run --rm admin recovery pending

recovery-code:
	docker compose run --rm admin recovery issue $(if $(filter command line,$(origin USER)),--user '$(USER)') $(if $(INSTALLATION),--installation '$(INSTALLATION)')

# The terminal host (compose.terminal.yaml), separate from everything above. Its settings live in .env.terminal.
TERMINAL_READ_TOKEN := sed -n 's/^TERMINAL_TOKEN=//p' .env.terminal | tail -n 1 | tr -d '\r\n'
# The container gets only the token's hash, because an agent in it can read the container's environment.
TERMINAL_COMPOSE := TERMINAL_TOKEN_SHA256=$$($(TERMINAL_READ_TOKEN) | openssl dgst -sha256 -r | cut -c 1-64) \
	$(COMPOSE) --env-file .env.terminal --file compose.terminal.yaml

# Build and start, and wait until it is healthy. A changed image or setting replaces the container, which ends
# the running shell; the home folder stays.
terminal-up: terminal-token
	@grep -Eq '^OPENROUTER_API_KEY=.' .env.terminal || echo "OPENROUTER_API_KEY is empty in .env.terminal: the shell works, opencode has no model." >&2
	@$(TERMINAL_COMPOSE) up --detach --build --wait --wait-timeout 120 || { echo "The terminal host did not start: check 'make terminal-logs'." >&2; exit 1; }
	@echo "Terminal host is at $$($(TERMINAL_COMPOSE) port terminal 8436), path /v1/terminal"

terminal-down: terminal-token
	@$(TERMINAL_COMPOSE) down

terminal-logs: terminal-token
	@$(TERMINAL_COMPOSE) logs --follow terminal

# Create .env.terminal (mode 0600), and a token when it has none. A short token is refused: it guards a remote
# shell, and the container could guess it from the hash. The token is never printed; printf is a shell builtin,
# so it does not show in `ps` either.
terminal-token:
	@set -e; umask 077; file=.env.terminal; \
	[ -e $$file ] || cp .env.terminal.example $$file; \
	chmod 600 $$file; \
	if ! grep -Eq '^TERMINAL_TOKEN=.' $$file; then \
		token=$$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n'); \
		test $${#token} -eq 43 || { echo "Could not create a token with openssl." >&2; exit 1; }; \
		rest=$$(grep -v '^TERMINAL_TOKEN=' $$file || true); \
		printf '%s\nTERMINAL_TOKEN=%s\n' "$$rest" "$$token" > $$file; \
		echo "Wrote a new TERMINAL_TOKEN to $$file."; \
	fi; \
	token=$$($(TERMINAL_READ_TOKEN)); \
	test $${#token} -ge 43 || { echo "TERMINAL_TOKEN in $$file is too short: delete that line and run 'make terminal-token'." >&2; exit 1; }

# Prints the token on purpose, to paste into the app.
terminal-show-token:
	@test -e .env.terminal && token=$$($(TERMINAL_READ_TOKEN)); \
	test -n "$$token" || { echo "There is no token yet: run 'make terminal-token'." >&2; exit 1; }; \
	echo "$$token"

# The checks GitHub CI used to run, run locally before every PR and again on main after every merge: the Go
# API and terminal host (race tests, vet, build, and both images with a quick look inside) and the ModuleKit
# package tests.
# DEVELOPER_DIR picks the full Xcode, since the package tests need its macOS 26 SDK.
verify: verify-go verify-modulekit

verify-go:
	go test -race ./...
	go vet ./...
	go build ./...
	docker build -t ios-super-app-api:verify .
	docker run --rm --entrypoint /bin/sh ios-super-app-api:verify -c 'test -s /etc/ssl/certs/ca-certificates.crt'
	docker build -f Dockerfile.terminal -t ios-super-app-terminal:verify .
	docker run --rm --entrypoint /bin/bash ios-super-app-terminal:verify -lc 'set -e; superapp help >/dev/null; tmux -V; opencode --version; command -v terminal-host git curl npm >/dev/null'
	docker run --rm --entrypoint /bin/sh ios-super-app-terminal:verify -c 'case "$$PATH" in *home*) echo "The image PATH must leave out the home volume" >&2; exit 1;; esac'

verify-modulekit:
	cd ios/Packages/ModuleKit && DEVELOPER_DIR=$${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer} swift test
