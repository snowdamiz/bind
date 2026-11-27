# Scalar query compiler

`Kinds.Scalar.Scalar.compile_scalar(scope, query)` returns one ClickHouse
statement with a project ID and bound parameters. `read_scalar(reader, scope,
query)` executes that statement with the project's read-only ClickHouse role
and returns a `ScalarRow`. The column names and order come from the measure
list. Each cell holds the exact numeric text or `None` for SQL `NULL`.

`ScalarScope` takes the authorized project, requested event or log source,
current half-open window in Unix nanoseconds, resolved registry fields, and
current deletion journal. An event source carries the visibility snapshot and
authorized event IDs. `QueryRelation.compile_relation` owns the storage
layout, tenant predicate, and visibility checks. Scalar resolves field
references by registry ID against those same bindings.

`ScalarQuery` takes global filters, a list of named measures, and a comparison
mode. Measure-local predicates apply to their own aggregate. A previous-period
comparison returns an optional second list of cells for the immediately
preceding window of the same duration. Both periods share one compiled
relation, and both apply the same global and measure-local filters.

`count` counts rows or non-null values in its optional column.
`count_distinct` uses exact distinct counting of non-null values. `rate`
divides the qualifying count by the elapsed seconds in the period. Empty
inputs produce zero for these three measures. Other aggregates produce null
when every qualifying value is missing or, for float fields, nonfinite.
Integer sum uses a wide accumulator. Percentiles use ClickHouse's approximate
quantile aggregate.

Formulas take typed postfix terms. For example, the terms `Reference("errors")`,
`Reference("total")`, and `Divide` represent `errors / total`. Formulas can
reference other measures in any order. The compiler rejects cycles and
unknown references. Arithmetic uses Float64 and returns null for null
operands, division by zero, or nonfinite results.

## Shared integration

The external query IR adapter still needs to parse filter values and formulas
into typed terms after registry resolution. The proposed helper for scalar,
series, and breakdown resolves filters against the relation's projected
columns and lowers typed filters, aggregates, and formulas to SQL with
`QueryParameter` bindings. The scalar implementation keeps that code in its
own directory. Project-wide count rollups need a verified rollup relation
and a complete-bucket eligibility check before the adapter can select them.

## Verification

Run both commands from the repository root with the Mesh compiler built
from the repository pin. The native fixture also needs Docker Compose and
the `clickhouse/clickhouse-server:26.3.72.6` image.

```sh
.build/toolchain/bin/meshc test lib/query/kinds/scalar/fixtures/mesh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/scalar/fixtures/verify.py
```

The Mesh tests compare exact SQL and parameters for event and log relations.
The native fixture applies the committed ClickHouse migrations in a
disposable Compose project. It exercises two tenants, event generation
visibility, deletions, parser slot changes, time boundaries, local filters,
formulas, and null results under the dashboard role.
