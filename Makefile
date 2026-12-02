.PHONY: eval-grouping migrate
eval-grouping:
	python3 -B -m evals.grouping run

migrate:
	./scripts/migrate

ENV ?= local
MESHC ?= $(or $(wildcard $(CURDIR)/.build/toolchain/bin/meshc),meshc)
COMPOSE = docker compose --progress plain \
	--project-directory "$(CURDIR)/infra/local" \
	-f "$(CURDIR)/infra/local/compose.yml"

.PHONY: build dev dev-down smoke

build:
	MESHC="$(MESHC)" scripts/build-services

dev:
	@test "$(ENV)" = local
	infra/local/require-local-docker
	scripts/dev-services preflight
	$(MAKE) build
	$(COMPOSE) up -d --wait --wait-timeout 180 postgres clickhouse minio
	$(COMPOSE) run --rm --no-deps -T minio-init
	$(COMPOSE) config --format json | infra/local/migrate
	scripts/dev-services start

smoke:
	@test "$(ENV)" = local
	infra/local/require-local-docker
	scripts/dev-services check
	$(COMPOSE) run --rm --no-deps -T --entrypoint /bin/sh \
		-v "$(CURDIR)/scripts/smoke-storage:/smoke-storage:ro" \
		minio-init /smoke-storage

dev-down:
	@test "$(ENV)" = local
	infra/local/require-local-docker
	$(COMPOSE) --profile init down --remove-orphans
