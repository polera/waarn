CONTAINER_TOOL ?= podman
COMPOSE_TOOL ?= podman-compose

.PHONY: deps compile test format format-check audit check migrate run build-image up down site-build site-serve clean

deps:
	mix deps.get

compile:
	mix compile --warnings-as-errors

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
	$(CONTAINER_TOOL) build -t warn:local .

up:
	mkdir -p .data/postgres
	$(COMPOSE_TOOL) -f compose.yaml up --build --force-recreate

down:
	$(COMPOSE_TOOL) -f compose.yaml down

site-build:
	hugo -s site

site-serve:
	hugo server -s site

clean:
	rm -rf _build deps site/public
