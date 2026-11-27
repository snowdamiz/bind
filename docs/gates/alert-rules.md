# T8.1 alert rule API gate

## HTTP and storage

The browser API uses the project path `/v1/projects/:project_id/alerts/rules`. A visible project member can read the collection, an individual rule, or a specific version. The item path appends `/:rule_id`, and the version path appends `/versions/:version` to the item path. Writes require a current owner, admin, or member role, the app origin, and the session CSRF token.

| Request | Body | Success |
| --- | --- | --- |
| GET collection | | 200 with rules ordered by ID |
| GET item | | 200 with the head spec and validation result |
| GET version | | 200 with the immutable version and its actor and timestamp |
| POST collection | `expected_version` is null, with a spec | 201 with the ID and version |
| POST item | `expected_version` is a decimal string, with a full replacement spec | 200 with the ID and version |
| DELETE item | `expected_version` is a decimal string | 200 with the ID and tombstone version |

PostgreSQL keys both tables by project and rule ID. A write appends one version, advances the head, and records an audit entry in one transaction. A stale head returns 409. A delete hides the head from normal reads and leaves a null spec at the tombstone version. The version endpoint still exposes the prior versions to authorized readers. Deleted IDs stay reserved. Quota rules keep their type and reject deletion. The live limits are 100 rules per project and 20 rules with raw queries. [Alert migration](../../db/migrations/postgres/20261127064500_alert_rules.up.sql)

## Save validation

The API validates closed JSON for threshold, change, anomaly, absence, ingestion stopped, quota, new error template, and drift. A threshold condition uses a query measure, a comparison operator, and a value. Change, anomaly, and absence use a measure-only condition, which defaults to the sole measure. The comparison direction is up, down, or either. An absence rule requires a count. An ingestion-stopped rule uses a 15-minute production log count grouped by environment and service. [Alert contract](../plan/12-alerts.md)

The scoped query compiler validates registry references and prepares scalar and one-dimension breakdown queries. The save path also compiles the five built-in rollup queries and uses the same scoped ClickHouse executor. Each metric save measures its query using a window based on the current minute and the rule delay. A change with offset window uses the IR's previous-period comparison or two rollup reads. Explicit offsets shift the prior read by one or seven days. The version stores statement count, elapsed time, rows read, and result count. Save validation uses the dashboard reader's limits. The final transaction rechecks session, project role, registry epoch, deletion epoch, and expected version.

## Verification

Run the gate from the repository root with the pinned Mesh compiler and matching runtime archive. Set `PG_BINDIR` if `pg_config` selects a different PostgreSQL installation. The fixture uses the local ClickHouse 26.3.72.6 image by default.

~~~sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin python3 services/api/alerts/tests/verify.py
~~~

The gate passed on the repository's Mesh pin, PostgreSQL 17.11, and ClickHouse 26.3.72.6. It started the real API, signed in against a loopback email fixture, and applied the PostgreSQL and ClickHouse migrations. It saved all eight rule types and checked that rejected shapes, retired fields, and missing or foreign references made zero ClickHouse requests. It checked all five rollup results, a scalar result of 57 after deletion and visibility filters, the breakdown comparison periods, and the tenant and read-only bindings on each query.

The gate also exercised CSRF, viewer permissions, revocation during a save, a registry retirement during a save, concurrent and stale head writes, tombstone history, both rule limits, chained audit entries, and row-level security under the API and worker roles. It rolled the migration back, reapplied it, and verified physical project deletion removed rule data. The fixture stopped the API and PostgreSQL, removed its temporary directory, and removed its ClickHouse container, network, and volume. [Executable fixture](../../services/api/alerts/tests/verify.py)

## Remaining wiring

- T8.2 and T8.5 own the worker evaluator, state replay for the 14-day backtest, and evaluate-now and test-fire endpoints. This gate exercises save-time query execution. Anomaly baselines, ingestion regularity, and absence lookback need evaluator data.
- Quota, new error template, and drift rules persist with validation marked `not_applicable`. They still need the usage, registry, and drift event consumers. Organization quota provisioning and the system and agent authors belong to later work. This API currently publishes user-owned project rules.
- T8.4 owns channel storage and lookup. The API currently accepts an empty `channels` array for project defaults and rejects explicit channel IDs.
- The rollup tables lack release, and the actor rollup has environment and event dimensions only. Built-in saves reject unavailable dimensions. The save also returns 503 when the journal requires record exclusions that the rollups cannot represent.
- The current registry represents field retirement and can reject missing event IDs. Event types have no retirement marker on this parent. Detection of a newly broken saved rule and owner notification depend on the evaluator and drift work.
