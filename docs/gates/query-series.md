# Series query compiler

`Series.compile_series(project_id, source, journal, fields, query)` takes the
same authorized source, visibility snapshot, deletion decision, and registry
bindings as `QueryRelation.compile_relation`. Pass a resolved, half-open UTC
window in nanoseconds. A registry column names a field ID, which the compiler
maps to its projected `fN` alias. The result contains SQL, HTTP parameters, the
project ID for the read role's project setting and quota key, and the chosen
interval in seconds. [Series compiler](../../lib/query/kinds/series/series.mpl)
· [Scoped relation contract](query-relation.md)

Rows contain `period`, a UTC `bucket`, optional `gN` group values, and `mN`
measure values in request order. Period `0` is current. Period `1` shifts
timestamps from the preceding equal-length window onto the current bucket
axis. The query returns buckets and groups with qualifying rows. Measure
filters affect individual aggregates. Counts and distinct counts are exact,
numeric aggregates return null when they have no input, and division by zero
returns null. Formulas take typed postfix terms. For example, revenue divided
by orders is the revenue reference, the orders reference, and the divide
operation. Rate counts qualifying rows per second of overlap between the
bucket and the window.

The current window spans at most 396 days. An explicit interval ranges from
1 second to 14 days and can yield up to 1,000 buckets per period. Auto picks
the smallest supported interval that yields at most 48 buckets. The compiler
supports six group columns and sixteen measures per query.

The shared IR adapter still owns schema validation, relative range resolution,
authorized registry lookup, and selection of an eligible rollup source. The
typed compiler accepts the event and log sources supported by `QueryRelation`.
Shared expression extraction is pending the other kind compilers.

## Verification

Run from the repository root with the pinned Mesh toolchain, Docker Compose,
and the local `clickhouse/clickhouse-server:26.3.72.6` image.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/series/fixtures/verify.py
```

The native fixture matched three SQL and HTTP binding goldens, applied the
committed ClickHouse migrations, and executed these cases as the dashboard
read role.

| Case | Verified result |
| --- | --- |
| Grouped 7-day event series | Three rows in 6-hour buckets. Fixed and overflow slots contributed to the same group. Measure filters returned counts and sums independently. |
| Section 7 revenue, orders, and average order value | Four daily rows. The latest populated bucket had revenue 36 across four orders in the current period and 16 across one order in the previous period. |
| Second tenant | One row at the same event ID with amount 700. |
| Project deletion | Zero rows. |
| Log-backed series with a shifted previous period | Four rows. Nanosecond boundaries, partial-bucket rates, bound text, and null-safe formulas matched the expected values. The same typed formulas compiled twice in one native process. |

Pending, superseded, unlisted-generation, and journal-excluded rows were
absent from the event aggregates. Invalid queries were rejected before read
execution. The Compose project and its volumes were removed after the run.
[Fixture](../../lib/query/kinds/series/fixtures/verify.py) ·
[SQL goldens](../../lib/query/kinds/series/fixtures/golden)
