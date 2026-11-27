# T6.4 dashboard planning transport gate

The loopback gate builds the planner with the Bind Mesh pin and applies the real metering migration to a disposable PostgreSQL database. It changes only the HTTP destination in a temporary source copy. [Mesh pin](../mesh-pin.md) · [Gate source](../../services/worker/dashboard/planning/tests/verify_transport.py)

The gate passed on macOS arm64 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and PostgreSQL 17.11. The provider observed 10 requests. It saw a committed reservation before the successful request, the closed 40-candidate schema, and a redacted prompt. Malformed and duplicate content, unknown candidate IDs, and stale response references settled as `invalid_json`. A rate limit also settled once. All returned the same ranked fallback for the same blank layout and budgets. Consent and guard denials, a cross-project profile, an empty workload, and a budget denial opened zero connections.

```sh
MESHC_BIN=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
PG_BINDIR=/path/to/postgresql/bin \
python3 -B services/worker/dashboard/planning/tests/verify_transport.py
```

## Planning API

The trusted stage adds `bind-dashboard-planning` as a Mesh path dependency and calls the planner.

```text
DashboardPlanner.plan_dashboard(pool, input, profile, config)
  -> PlannedDashboard!PlanningError
```

- `input` is the closed `PlannerInput`, built from one project's ranked shortlist and layout at the base revision. Use a server-generated UUID v4 as the run ID.
- `profile` is an optional `ScopedPlannerProfile` with that project's ID and its saved `ProfileOutput`. Load the profile, shortlist, layout, and current model-processing decision under the same project scope.
- `config` is a `PlannerCall` with the project ID, the `GuardPolicy`, the approved fast endpoint slugs, the worst-case nanoUSD reservation across those endpoints, and the run's addition and new-page budgets. Configure the `dashboard.plan` purpose in `llm_purpose_limits` and give the worker the `openrouter_api_key` credential.

`LlmTransport.complete_model_text` sends the guard's exact request body through the shared transport. It passes the original assistant content string to the planner before any JSON parsing of that string. `LlmTransport.complete_model` continues to pass parsed JSON to its decoder. [Transport gate](llm-transport.md)

The response schema uses a segmented reference derived from the full run UUID. The decoder checks the reference and the base revision. The provider routing session, metering key, and returned plan carry the original UUID. The guard rejects the request if it would change any authorized schema ID.

The planner uses turn `0` and makes at most one guarded, metered provider attempt. It rejects a reply if the closed decoder reports any dropped operation. Provider failures and metering denials select the deterministic plan. Consent, scope, guard, and transport bookkeeping errors return a typed error.

`PlannedDashboard` contains the validated `PlannerResponse` and either `ModelPlan` or `DeterministicPlan` with an optional typed failure. The deterministic plan groups the shortlist by the archetypes' default pages and picks candidates in rank order. An empty layout gets up to four pages and 24 items, with one section per page and at most four metric tiles per section. The caller can lower the page and item budgets. For a populated layout the fallback returns an empty patch list because the snapshot gives references without default-page mappings.

The stage owner persists the result and handles Jobs state. The execute and publish stages own live ClickHouse health, admission against current budgets and ownership, materialization, and the transactional revision fence. Provider schema acceptance and the first live demo publication remain integration checks. [Response contract](dashboard-planning-response.md)
