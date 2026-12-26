.DEFAULT_GOAL := help
# worker/ and demo/ are directories too: without this, `make worker` and `make demo` find them
# up to date and run nothing.
.PHONY: help install db-up db-down db-install worker status demo test test-llm lint format \
	typecheck check bench-failure bench-scale bench-lanes changelog-release release-notes \
	worker-image extension-image test-extension build secrets-check clean

PG_PORT ?= 4460
export DATABASE_URL ?= postgresql://aidb:aidb@localhost:$(PG_PORT)/aidb
# The development secrets come from Infisical (project in .infisical.yaml, environment dev):
# `infisical login` once, then every target that calls a model runs through here. The tests
# that call none, the benchmarks and the CI need nothing.
# A worker/.env wins: whoever has no access to Infisical copies worker/.env.example and goes
# on as before, and so does anyone when Infisical is down. CI has no Infisical and sets its own.
# Infisical overrides the variables already in the environment: to change one for a single
# run, set it after $(SECRETS) (`$(SECRETS) env NAME=value cmd`) or use a .env. DATABASE_URL
# above is set that way, so `make worker DATABASE_URL=...` reaches the database it names.
SECRETS := $(if $(or $(wildcard worker/.env),$(CI)),,infisical run --silent --env=dev --)
# The example that lists the names of each Infisical environment (make secrets-check env=<env>).
SECRETS_EXAMPLE_dev := worker/.env.example

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-14s\033[0m %s\n", $$1, $$2}'

install: ## Install worker dependencies
	cd worker && uv sync

db-up: ## Start Postgres in Docker (port $(PG_PORT))
	docker compose -f demo/compose.yml up -d --wait

db-down: ## Stop Postgres
	docker compose -f demo/compose.yml down

db-install: ## Apply sql/ to the database
	cd worker && uv run pgbee install

worker: ## Run the worker loop
	cd worker && $(SECRETS) env DATABASE_URL='$(DATABASE_URL)' uv run pgbee run

status: ## Show derived columns and queue state
	cd worker && uv run pgbee status

demo: ## Seed the demo, declare derived columns, run the worker (asks before spending)
	cd worker && $(SECRETS) env DATABASE_URL='$(DATABASE_URL)' uv run python ../demo/run.py --reset

test: ## Run tests (needs db-up)
	cd worker && uv run pytest

test-llm: ## Run also the tests that call a real model (costs money)
	cd worker && $(SECRETS) env DATABASE_URL='$(DATABASE_URL)' uv run pytest -m 'not extension'

lint: ## Lint
	cd worker && uv run ruff check . ../demo ../bench ../.github/scripts

format: ## Format
	cd worker && uv run ruff format . ../demo ../bench ../.github/scripts

typecheck: ## Type check
	cd worker && uv run mypy src tests ../demo ../bench ../.github/scripts

check: ## Full quality pass (format, lint, typecheck, test)
	$(MAKE) format
	$(MAKE) lint
	$(MAKE) typecheck
	$(MAKE) test

bench-failure: ## Failure injection, pgbee against three app-side designs (fake model, no cost; seed=7)
	cd worker && uv run python ../bench/failure/chaos.py --seed $(or $(seed),7)

bench-scale: ## Declaration, bulk loads and claims on 1M rows (no model)
	cd worker && for c in backfill bulk-trigger bulk-disabled blocked wide; do \
		uv run python ../bench/scale.py $$c --out ../bench/results/scale-$$c.json || exit 1; done

bench-lanes: ## One loop against one lane per backend, simulated model latencies
	cd worker && uv run python ../bench/lanes.py --out ../bench/results/lanes.json

changelog-release: ## Turn Unreleased into a release in CHANGELOG.md (version=X.Y.Z, must match pyproject)
	@test -n "$(version)" || (echo "usage: make changelog-release version=X.Y.Z" && exit 1)
	@grep -q '^version = "$(version)"' worker/pyproject.toml || \
		(echo "worker/pyproject.toml is not at $(version): bump it first" && exit 1)
	python3 .github/scripts/changelog.py release $(version)

release-notes: ## Print the GitHub release text of a version (version=X.Y.Z)
	@python3 .github/scripts/changelog.py notes $(version)

worker-image: ## Build the worker image pgbee-worker:dev (configuration from the environment only)
	docker build -t pgbee-worker:dev worker

extension-image: ## Build the Postgres image with CREATE EXTENSION pgbee available (pgbee-postgres:dev)
	rm -rf worker/dist/extension
	cd worker && uv run pgbee extension-files dist/extension
	docker build -f docker/postgres/Dockerfile -t pgbee-postgres:dev worker/dist/extension

test-extension: extension-image ## Extension tests (create, update chain, dump and restore) on a throwaway container, port 4463
	docker rm -fv pgbee-ext-test >/dev/null 2>&1 || true
	docker run -d --name pgbee-ext-test -e POSTGRES_USER=aidb -e POSTGRES_PASSWORD=aidb \
		-e POSTGRES_DB=aidb -p 4463:5432 pgbee-postgres:dev >/dev/null
	until docker exec pgbee-ext-test pg_isready -U aidb -h localhost >/dev/null 2>&1; do sleep 1; done
	cd worker && uv run pytest -m extension; status=$$?; docker rm -fv pgbee-ext-test >/dev/null; exit $$status

build: ## Build the worker wheel and sdist (SQL files included) into worker/dist
	cd worker && rm -rf dist && uv build

secrets-check: SECRETS_ENV = $(or $(env),dev)
secrets-check: SECRETS_EXAMPLE = $(SECRETS_EXAMPLE_$(SECRETS_ENV))
secrets-check: ## Compare the example with the secrets in Infisical (env=dev by default)
	@# Required names are the uncommented ones in the example, optional ones are commented
	@# (`# NAME=default`): a required name must be in Infisical, any name there must be in the example.
	@test -n "$(SECRETS_EXAMPLE)" || { echo "secrets-check: no example for env=$(SECRETS_ENV), set SECRETS_EXAMPLE_$(SECRETS_ENV)"; exit 1; }
	@{ sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/required \1/p; s/^#[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\)=.*/optional \1/p' $(SECRETS_EXAMPLE); \
	   infisical export --silent --env=$(SECRETS_ENV) --format=dotenv | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/infisical \1/p'; } \
	| awk '{ seen[$$2] = seen[$$2] " " $$1 } \
	  END { bad = 0; for (k in seen) { \
	    if (seen[k] ~ /required/ && seen[k] !~ /infisical/) { print "missing in Infisical: " k; bad = 1 } \
	    else if (seen[k] ~ /infisical/ && seen[k] !~ /required|optional/) { print "not in $(SECRETS_EXAMPLE): " k; bad = 1 } }; \
	    exit bad }' \
	&& echo "secrets-check: $(SECRETS_EXAMPLE) and Infisical ($(SECRETS_ENV)) agree"

clean: ## Remove build artifacts
	rm -rf worker/dist worker/.venv worker/.pytest_cache worker/.mypy_cache worker/.ruff_cache
	find . -name __pycache__ -type d -prune -exec rm -rf {} +
