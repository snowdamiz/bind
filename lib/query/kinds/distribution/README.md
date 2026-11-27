# Distribution query compiler

Import `compile_distribution` and `DistributionOptions` from
`Kinds.Distribution.Compile`. Pass the authorized project, query window,
`EventRows` source with its visibility snapshot, current deletion decision,
and one resolved integer or float registry field with its parser era bindings.
[QueryRelation contract](../../../../docs/gates/query-relation.md)

`DistributionOptions.buckets` sets the maximum number of adaptive histogram
bins, from 1 through 128. `quantile_bps` accepts up to 16 distinct levels
from 0 through 10,000 basis points. For example, `[5000, 9500]` requests
the median and 95th percentile. An empty list requests a histogram alone.

`CompiledDistribution` contains the scoped project ID, SQL, and ordered
ClickHouse HTTP parameters. Bind every parameter and use the returned project
ID for the read-only connection's tenant setting and quota key.

The SQL returns one row.

| Column | Meaning |
| --- | --- |
| `row_count` | Rows in the scoped relation, including those with no usable sample. |
| `sample_count` | Rows with a finite numeric value in the field. |
| `missing_count` | Rows with a null or non-finite value. This includes selected events where the field is unavailable. |
| `histogram` | Adaptive bins as `(lower, upper, weight)` tuples with Float64 values. Weights can be fractional. |
| `quantiles` | Approximate Float64 values in the order of the requested levels. |

Both arrays are empty when `sample_count` is zero. Use `row_count` to
distinguish no matching rows from matching rows without samples.

ClickHouse computes both aggregates.
[Histogram](https://clickhouse.com/docs/reference/functions/aggregate-functions/parametric-functions#histogram)
and [quantiles](https://clickhouse.com/docs/reference/functions/aggregate-functions/quantiles)

The dashboard API uses `compile_distribution_query` for external Query IR.
It resolves the selected field and filter fields in the authorized registry,
accepts 2 through 200 buckets, and can return a previous-period histogram
from the same scoped read. [Dashboard verification](../../../../docs/gates/dashboard-distribution.md)

## Verification

Run from the repository root with the pinned Mesh compiler, Docker Compose,
and the local ClickHouse 26.3.72.6 fixture image.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/distribution/verify.py
```

The fixture compares the compiled SQL with the golden file and checks rejected
inputs. [Fixture](verify.py) · [Golden SQL](fixtures/distribution.golden.sql)

It applies the committed migrations in a disposable ClickHouse instance,
then runs the compiled Mesh executable using the dashboard read role.
The fixture supplies two tenant scopes, fixed and overflow parser eras,
pending and superseded generations, and record and project deletion decisions.

```text
Golden SQL matched
10 invalid requests rejected during compilation
ClickHouse 26.3.72.6, bind.events ReplicatedMergeTree
8 Mesh reads passed counts, histogram bounds and weights, and ordered quantiles
```
