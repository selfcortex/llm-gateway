SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

AI_COMPOSE_DIR ?= $(HOME)/ai-compose
export AI_COMPOSE_DIR
export GW_UID := $(shell id -u)
export GW_GID := $(shell id -g)
COMPOSE = docker compose --env-file "$(AI_COMPOSE_DIR)/.env"
KEY_FILE := secrets/keys/default.key

.PHONY: init render validate up down logs test

init:
	docker network inspect ai-net >/dev/null
	test -s "$(AI_COMPOSE_DIR)/secrets/llama_api_key"
	install -d -m 700 secrets/keys gw-data
	@if [[ ! -e $(KEY_FILE) ]]; then \
		umask 077; tmp=$$(mktemp secrets/keys/.default.XXXXXX); \
		trap 'rm -f "$$tmp"' EXIT; \
		openssl rand -hex 32 > "$$tmp"; \
		ln -T "$$tmp" $(KEY_FILE) || test -s $(KEY_FILE); \
	fi

render: init
	@key=$$(<$(KEY_FILE)); [[ "$$key" =~ ^[[:xdigit:]]{64}$$ ]]; \
	hash=$$(printf '%s' "$$key" | sha256sum); \
	tmp=$$(mktemp config/.gateway.XXXXXX); trap 'rm -f "$$tmp"' EXIT; \
	sed "s/@KEY_HASH@/$${hash%% *}/" config/gateway.tmpl.yaml > "$$tmp"; \
	if ! cmp -s "$$tmp" config/gateway.yaml; then mv -f "$$tmp" config/gateway.yaml; fi

validate: render
	$(COMPOSE) config -q
	$(COMPOSE) run --rm --no-deps gateway --validate-only -f /config/gateway.yaml

up: validate
	$(COMPOSE) up -d --force-recreate gateway

down:
	$(COMPOSE) down

logs:
	$(COMPOSE) logs -f gateway

test:
	bash scripts/smoke.sh
