# Dashboard series query gate

The native fixtures passed against Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11, and ClickHouse 26.3.72.6. They use disposable loopback servers and the committed storage migrations. No browser or Docker is required.

```sh
MESHC=/path/to/meshc python3 lib/query/ir/series/tests/verify.py
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgresql-17/bin \
  CLICKHOUSE_BIN=/path/to/clickhouse python3 services/api/dashboard_query/tests/verify.py
```

- The decoder rejects unknown and duplicate object keys, conflicting time forms, invalid IDs, malformed filters, and invalid formula syntax. It accepts the section 7 series example and exercises event lists and project sources. [Decoder fixture](../../lib/query/ir/series/tests/verify.py)
- The HTTP fixture starts `services/api`, signs in, and checks membership under `bind_api`, the request origin, and the CSRF token. Foreign projects, foreign and retired references, and malformed IR produce zero ClickHouse SELECTs. The fixture verifies that a short-range credential serves recent data by itself and that `bind_dash_long` returns an event outside the 60-day window. [HTTP fixture](../../services/api/dashboard_query/tests/verify.py)
- The exact section 7 example returned revenue 57 across two orders in the current period and revenue 10 across one order in the previous period. The test includes a pending generation, a superseded parse, a deleted record, and a foreign-project canary. A grouped query verifies measure-local severity, an integer `IN` filter, and historical slot selection. A project-wide query counts raw Logs rows. [Series example](../../lib/query/schema/fixtures/valid/query-section7-series.json)
- A repeated request reused the same sample and query timestamp, reported increased age, and issued no extra SELECT. New registry and deletion versions bypassed the cached result. The fixture verified both dashboard read roles with `readonly=1` and only the authorized project quota key. It also checked the existing Logs envelope and a revoked membership. [HTTP fixture](../../services/api/dashboard_query/tests/verify.py)
- The existing series compiler fixture passed all three SQL and binding goldens and all five execution cases against the same pinned native ClickHouse fixture. [Compiler fixture](../../lib/query/kinds/series/fixtures/verify.py)

## Route and activation

`POST /v1/projects/:project_id/dashboard/query` accepts closed `kind: series` IR. The response gives `interval_seconds`, ordered measure and group names, ordered rows, a sample of the first five rows, and cache freshness. Column aliases `m0` and `g0` index the corresponding names. `period` is `0` for current and `1` for previous. Relative ranges end at the current bucket start so equivalent requests use stable time bindings.

This slice uses approved parser receipts for field projections. Project-wide series use raw `bind.logs`. The existing series compiler caps filter lists at 16 and `in` operands at 32. The decoder rejects a series `limit`, `actor` and `account` measures, and `exists: false` because the compiler lacks those forms.

The API uses the Logs ClickHouse endpoint and `bind_dash` credential for short-range queries. For queries whose oldest scan reaches past 60 days, the API uses `bind_dash_long` on the same endpoint. Provision the long-range password at `$CREDENTIALS_DIRECTORY/clickhouse_dash_long_password` or set `BIND_DASH_LONG_CLICKHOUSE_PASSWORD_FILE` to its path. A missing short-range credential disables Series reads. A missing long-range credential makes only long-range reads return `503 dashboard_query_unavailable`. [API assembly](../../services/api/server.mpl)

The API reads the live PostgreSQL deletion journal before compilation and again before returning the result. It returns `503 dashboard_query_unavailable` when the deletion decision is unavailable, pending, or changes during the read. [Execution boundary](../../services/api/dashboard_query/execution.mpl)
