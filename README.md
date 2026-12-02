# Bind

Bind is an agent-run logging and analytics service. Developers send logs and connect a GitHub repo. Agents turn the logs into typed events and build the dashboards.

This repository holds the implementation plan and the Bind codebase. The service is under active development; individual acceptance gates are recorded in the plan.

- Start with [docs/plan.md](docs/plan.md). It holds the index, the decisions and the review record.
- [docs/plan/00-main-loop.md](docs/plan/00-main-loop.md) explains the main loop in plain terms.
- [docs/brand.md](docs/brand.md) records the approved Bind brand identity and canonical SVG assets.
- `node docs/plan/cost-model.mjs` prints the cost model that section 16 quotes.
- `.audit/research/` holds the research fact sheets that the plan cites, gathered on 2026-11-26. `charts.md` is from 2026-12-01.

## Local development

See [the local stack guide](infra/local/README.md) for the digest-locked database and MinIO dependencies, direct Mesh health endpoints, canonical migration command and current native loopback qualification status. Run `make dev` on an isolated development host, `make smoke` in another terminal, then stop the services and run `make dev-down`. No staging or production resources are used.
