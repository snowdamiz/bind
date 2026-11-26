# Bind

Bind is an agent-run logging and analytics service. Developers send logs and connect a GitHub repo. Agents turn the logs into typed events and build the dashboards.

## Build the Mesh services

Install Rust 1.99.0, LLVM 21.1, and `curl`. Build the pinned toolchain and the four services. `make build` builds the native codec for the host before linking the Mesh services.

```sh
make toolchain
make build
services/smoke-health
```

The smoke test checks `GET /healthz` on the gateway, API, loader, and worker. For the Apple Silicon toolchain setup, see the [Mesh development pin](docs/mesh-pin.md).

## Run the local stack

With Docker Compose running and the Mesh toolchain installed, start PostgreSQL, ClickHouse, MinIO, Envoy, and the four Mesh services.

```sh
make dev
```

From another terminal, run `make migrate` and `make smoke`. The smoke test checks the Mesh endpoints and Envoy readiness, then writes and reads back a fixture record in MinIO.

Press Ctrl-C to stop the Mesh services. Run `make dev-down` to stop the dependencies and keep their data volumes. If a port is already in use, set the same port override for both commands. [Local dependency settings](infra/local/README.md)

## Implementation plan

- Start with [docs/plan.md](docs/plan.md). It holds the index, the decisions and the review record.
- [docs/plan/00-main-loop.md](docs/plan/00-main-loop.md) explains the main loop in plain terms.
- `node docs/plan/cost-model.mjs` prints the cost model that section 16 quotes.
- `.audit/research/` holds the research fact sheets that the plan cites, gathered on 2026-11-26.
