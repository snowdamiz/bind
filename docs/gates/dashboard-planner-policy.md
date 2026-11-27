# T6.7 dashboard planner policy

`DashboardPlannerAuthority.load_dashboard_planner_config()` returns a validated
`DashboardPlannerConfig`. Load it with the Jobs worker's operator placements and
use the same placements for admission and execution. Apply migration
`20261127110922_dashboard_planner_policy` before enabling the Jobs authority.
Pass this callback to `DashboardCoordinator.planner_policy` with the scoped
application pool. [Mesh authority](../../services/worker/dashboard/jobs/dashboard_planner_authority.mpl)

```mesh
planner_policy: fn run -> read_dashboard_planner_policy(pool, placements, config, run) end
```

The callback checks the exact project and organization assignment. It reads
the stored setting on each call under `bind_worker` and transaction-local
organization and project scope. The SQL function exposes a single boolean and
requires a live project and its matching deletion authority. A valid project
with no setting row is enabled. A missing, mismatched, or deleted project
returns `Stopped("scope_denied")`. Database failures return `Retry`. The SQL
migration grants the worker execute access to the function. The existing meter
checks processing again at positive reservation time. [SQL function](../../db/migrations/postgres/20261127110922_dashboard_planner_policy.up.sql) · [Project model-processing authority](project-model-processing.md)

## Provider configuration

- Set `BIND_DASHBOARD_RUNS_PLANNER_MODE=disabled` and leave the endpoint and
  reservation settings empty for deterministic planning. The worker still
  checks database authority for the project.
- Set `BIND_DASHBOARD_RUNS_PLANNER_MODE=enabled` and supply
  `BIND_DASHBOARD_RUNS_FAST_ENDPOINTS` as a comma-separated subset of the §14
  starting list. The accepted slugs are `wafer/us`, `morph/fp8`,
  `inference-net/us`, and `particle-ai/us`. Use each slug once. The planner
  fixes the model to `deepseek/deepseek-v4.1-flash-1017` and the transport
  uses the US OpenRouter host. [Approved route](../plan/14-privacy-security-compliance.md#the-llm-route)
- In enabled mode, set `BIND_DASHBOARD_RUNS_RESERVED_NUSD` to a positive
  integer that covers the worst-case charge on every selected endpoint.
  Configure the background budgets and the `dashboard.plan` purpose limit in
  the existing meter. Provision `$CREDENTIALS_DIRECTORY/openrouter_api_key`
  for the worker and apply the §14 OpenRouter workspace and key controls.
  The transport checks the credential before reserving or sending. [Planner transport](dashboard-planning-transport.md) · [LLM transport](llm-transport.md)

## Native gate

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/worker/dashboard/jobs/tests/verify_planner_policy.py
```

The fixture uses disposable PostgreSQL and a synthetic loopback provider. It
checks the current project setting, tenant and placement scope, runtime role,
deletion state, narrow database grants, and malformed provider settings. It
holds a native policy read across a committed switch-off and verifies that the
reservation rejects the stale authorization. It exercises the production
planner and reconstructs the deterministic layout with zero connections and
zero spend rows when disabled. It also checks migration removal and replay.
[Native gate](../../services/worker/dashboard/jobs/tests/verify_planner_policy.py)

Passed on macOS arm64 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`
and PostgreSQL 17.11. The loopback saw one request before switch-off and one
after re-enable. Both had committed reservations for `dashboard.plan` on the
fixed `fast` model. The explicit disabled mode, project switch-off, stale
authorization, malformed configuration, and missing provider credential each
produced zero requests and zero new spend rows.
