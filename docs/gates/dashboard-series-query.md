# Dashboard aggregate query gate

The fixtures use Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11, ClickHouse 26.3.72.6, and the committed storage migrations. The HTTP fixture uses the local Compose image or a native executable supplied through `CLICKHOUSE_BIN`.

```sh
MESHC=/path/to/meshc python3 lib/query/ir/series/tests/verify.py
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgresql-17/bin \
  CLICKHOUSE_BIN=/path/to/clickhouse python3 services/api/dashboard_query/tests/verify.py
```

- The decoder rejects unknown and duplicate object keys, conflicting time forms, invalid IDs, malformed filters, and invalid formula syntax. It accepts the section 7 series example, the scalar fixture, and event and project sources. [Decoder fixture](../../lib/query/ir/series/tests/verify.py)
- The HTTP fixture starts `services/api`, signs in, and checks membership under `bind_api`, the request origin, and the CSRF token. Foreign projects, foreign and retired references, and malformed IR produce zero ClickHouse SELECTs. The fixture verifies that a short-range credential serves recent data by itself and that `bind_dash_long` returns an event outside the 60-day window. [HTTP fixture](../../services/api/dashboard_query/tests/verify.py)
- The exact section 7 example returned revenue 57 across two orders in the current period and revenue 10 across one order in the previous period. The test includes a pending generation, a superseded parse, a deleted record, and a foreign-project canary. A grouped query verifies measure-local severity, an integer `IN` filter, and historical slot selection. A project-wide query counts raw Logs rows. [Series example](../../lib/query/schema/fixtures/valid/query-section7-series.json)
- A repeated request reused the same sample and query timestamp, reported increased age, and issued no extra SELECT. New registry and deletion versions bypassed the cached result. The fixture verified both dashboard read roles with `readonly=1` and only the authorized project quota key. It also checked the existing Logs envelope and a revoked membership. [HTTP fixture](../../services/api/dashboard_query/tests/verify.py)
- The scalar fixture verified current and previous values, measure-local filters, exact large integers, and built-in template counts over project Logs. After deletion, the sum changed from `57` to `42`. A project tombstone returned zero for counts and `null` for sum and division. The direct scalar compiler's four SQL and binding tests also passed. [HTTP fixture](../../services/api/dashboard_query/tests/verify.py) · [Scalar compiler tests](../../lib/query/kinds/scalar/fixtures/mesh/tests/scalar.test.mpl)
- The breakdown fixture checked sort, precise numeric values, and separate top groups and Other rows for both periods. It distinguished a real null dimension from Other and verified long-range routing based on the previous window. The save fixture stored live evidence for a bar and a heatmap. [HTTP fixture](../../services/api/dashboard_query/tests/verify.py) · [Save fixture](../../services/api/dashboard/tests/verify_saves.py)
- The existing series compiler fixture passed all three SQL and binding goldens and all five execution cases against the same pinned native ClickHouse fixture. [Compiler fixture](../../lib/query/kinds/series/fixtures/verify.py)

## Route and activation

`POST /v1/projects/:project_id/dashboard/query` accepts closed `kind: series` IR. The response gives `interval_seconds`, ordered measure and group names, ordered rows, a sample of the first five rows, and cache freshness. Column aliases `m0` and `g0` index the corresponding names. `period` is `0` for current and `1` for previous. Relative ranges end at the current bucket start so equivalent requests use stable time bindings.

The same route accepts closed `kind: scalar` IR. The response gives `current` and `previous` maps keyed by measure name, plus cache freshness. Each value is a numeric string or `null`, and `previous` is `null` unless the query requests `previous_period`. Scalars use 30-second cache buckets. A scalar without `time` uses a 30-day window ending at the current bucket start.

The same route accepts closed `kind: breakdown` IR with one or two dimensions,
named measures, an optional sort, a limit up to 200, and an optional Other
bucket. The response uses `d0` and `d1` for dimensions and `m0` onward for
measures. `is_other` distinguishes an Other row from a real null dimension.
For comparisons, `period` is `0` for current and `1` for previous. Each period
has its own rank and limit within one ClickHouse statement.
[Breakdown compiler](../../lib/query/kinds/breakdown/README.md)

All three kinds use approved parser receipts for field projections and raw
`bind.logs` for project-wide queries. Series and scalar accept up to 16 filters
per list. Breakdown accepts up to 32 query filters and 16 per measure. Its
`in` filters accept up to 64 operands. `exists: false` checks for a missing
value. Actor and account measure aliases and a Series limit remain unsupported.

The API uses the Logs ClickHouse endpoint and `bind_dash` credential for short-range queries. For queries whose oldest scan reaches past 60 days, the API uses `bind_dash_long` on the same endpoint. Provision the long-range password at `$CREDENTIALS_DIRECTORY/clickhouse_dash_long_password` or set `BIND_DASH_LONG_CLICKHOUSE_PASSWORD_FILE` to its path. A missing short-range credential disables Series reads. A missing long-range credential makes only long-range reads return `503 dashboard_query_unavailable`. [API assembly](../../services/api/server.mpl)

The API reads the PostgreSQL registry epoch and deletion journal before
compilation and again before returning the result. It returns
`503 dashboard_query_unavailable` when either changes during the read or the
deletion decision is unavailable or pending. [Execution boundary](../../services/api/dashboard_query/execution.mpl)

If an absolute request crosses a cache boundary during compilation, the API
executes its original time bounds without the cache.
