.PHONY: up down logs status health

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
