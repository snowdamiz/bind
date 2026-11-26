.DEFAULT_GOAL := dev

ENV ?= local
COMPOSE_PROJECT_NAME ?= bind-$(notdir $(CURDIR))
COMPOSE = docker compose --progress plain --project-name "$(COMPOSE_PROJECT_NAME)" -f infra/local/compose.yml
MESHC ?= $(or $(wildcard $(CURDIR)/.build/toolchain/bin/meshc),meshc)
BIND_ENVOY_ADMIN_PORT ?= 9901
BIND_POSTGRES_PORT ?= 5432
BIND_CLICKHOUSE_HTTP_PORT ?= 8123

export COMPOSE_PROJECT_NAME

.PHONY: toolchain build dev dev-down smoke migrate eval-grouping

toolchain:
	git submodule update --init --depth 1 vendor/mesh
	scripts/build-mesh

build:
	MESHC="$(MESHC)" scripts/build-services

dev: build
	@test "$(ENV)" = local || { printf '%s\n' 'make dev supports ENV=local.' >&2; exit 1; }
	$(COMPOSE) up -d --wait --wait-timeout 120
	scripts/dev-services

dev-down:
	$(COMPOSE) down

smoke:
	@test "$(ENV)" = local || { printf '%s\n' 'make smoke supports ENV=local.' >&2; exit 1; }
	scripts/dev-services check
	curl --disable --noproxy '*' --fail --silent --show-error --max-time 5 http://127.0.0.1:$(BIND_ENVOY_ADMIN_PORT)/ready
	$(COMPOSE) run --rm --no-deps -T --entrypoint /bin/sh \
		-v "$(CURDIR)/scripts/smoke-storage:/smoke-storage:ro" minio-init /smoke-storage

ifeq ($(ENV),local)
ifeq ($(origin DATABASE_URL),undefined)
migrate: export DATABASE_URL = postgresql://bind@127.0.0.1:$(BIND_POSTGRES_PORT)/bind
migrate: export PGPASSWORD ?= bind_local_dev
endif
ifeq ($(origin CLICKHOUSE_URL),undefined)
migrate: export CLICKHOUSE_URL = http://127.0.0.1:$(BIND_CLICKHOUSE_HTTP_PORT)
migrate: export CLICKHOUSE_DATABASE ?= bind
migrate: export CLICKHOUSE_USER ?= bind
migrate: export CLICKHOUSE_PASSWORD ?= bind_local_dev
endif
endif

migrate:
	scripts/migrate

eval-grouping:
ifeq ($(strip $(MINER_CMD)),)
	mkdir -p .build
	"$(MESHC)" build evals/grouping/drain --output .build/bind-drain
	$(MAKE) -C evals/grouping eval-grouping MINER_CMD=../../.build/bind-drain
else
	$(MAKE) -C evals/grouping eval-grouping
endif
