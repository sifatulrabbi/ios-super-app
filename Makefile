.PHONY: up down logs status health recovery-pending recovery-code

up:
	docker compose build api
	docker compose run --rm migrate
	docker compose up --detach --no-build api

down:
	docker compose down

logs:
	docker compose logs --follow api

status:
	docker compose ps

health:
	curl --fail --show-error --silent http://127.0.0.1:8435/healthz
	@printf '\n'
	curl --fail --show-error --silent http://127.0.0.1:8435/readyz
	@printf '\n'

# Forgot PIN, issued by the operator. USER counts only when given on the command line, because every shell
# already exports USER as the login name: `make recovery-code` alone issues for the one pending account.
# INSTALLATION picks the device when the account has challenges pending on more than one.
recovery-pending:
	docker compose run --rm admin recovery pending

recovery-code:
	docker compose run --rm admin recovery issue $(if $(filter command line,$(origin USER)),--user '$(USER)') $(if $(INSTALLATION),--installation '$(INSTALLATION)')
