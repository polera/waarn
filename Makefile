CONTAINER_TOOL ?= podman
COMPOSE_TOOL ?= podman-compose
HELM ?= helm
HELM_CHART := charts/waarn

.PHONY: bootstrap deps deps-update compile proto test format format-check audit check migrate run build-image up down helm-deps helm-lint helm-test site-build site-serve clean

deps:
	mix deps.get

deps-update:
	mix deps.update --all

bootstrap:
	@mix archive.check >/dev/null 2>&1 || mix local.hex --force
	mix local.rebar --force --if-missing
	$(MAKE) deps
	$(MAKE) compile
	@echo 'Run make run for local development, or make up for the container stack with Postgres, Valkey, and Kafka.'

compile:
	mix compile --warnings-as-errors

proto:
	protoc --elixir_out=lib/waarn/sink/proto -I priv/protos priv/protos/waarn/sink/v1/prompt_response.proto

test:
	mix test

format:
	mix format

format-check:
	mix format --check-formatted

audit:
	mix hex.audit
	mix sobelow --config

check: format-check compile test audit

migrate:
	mix ecto.migrate

run:
	mix run --no-halt

build-image:
	$(CONTAINER_TOOL) build -t waarn:local .

up:
	mkdir -p .data/postgres
	$(COMPOSE_TOOL) -f compose.yaml up --build --force-recreate

down:
	$(COMPOSE_TOOL) -f compose.yaml down

helm-deps:
	$(HELM) repo add waarn-valkey https://valkey.io/valkey-helm/ --force-update
	$(HELM) repo add waarn-cloudnative-pg https://cloudnative-pg.github.io/charts --force-update
	$(HELM) dependency build $(HELM_CHART) --skip-refresh

helm-lint: helm-deps
	$(HELM) lint $(HELM_CHART) --strict --set image.repository=waarn
	$(HELM) lint $(HELM_CHART) --strict --set image.repository=waarn,postgresql.enabled=false,valkey.enabled=false,database.existingSecret=external,cache.existingSecret=external,ingress.enabled=true,ingress.host=api.example.test,podDisruptionBudget.enabled=true,serviceMonitor.enabled=true
	$(HELM) lint $(HELM_CHART) --strict --set image.repository=waarn,tls.existingSecret=waarn-tls,serviceMonitor.enabled=true
	$(HELM) lint $(HELM_CHART) --strict --set image.repository=waarn,migrations.enabled=true,bootstrap.existingSecret=waarn-bootstrap

helm-test: helm-deps
	HELM=$(HELM) ruby -e 'Dir["charts/tests/*_test.rb"].sort.each { |file| require File.expand_path(file) }'

site-build:
	hugo -s site

site-serve:
	hugo server -s site

clean:
	rm -rf _build deps site/public
