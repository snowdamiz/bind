# Breakdown query compiler

`Kinds.Breakdown.Compiler.compile_breakdown(project_id, window, source, journal,
fields, spec)` returns a `QueryRelation.ScopedRelation!String` with the query
SQL, ClickHouse HTTP bindings, and authorized project ID. The caller supplies
the same authorized project, read source, visibility snapshot, deletion
decision, and resolved registry fields as for `QueryRelation.compile_relation`.
Use the returned project ID for both `SQL_bind_project` and `quota_key` in the
read-only request. [QueryRelation contract](../../../../docs/gates/query-relation.md)

`BreakdownSpec` takes one or two distinct dimensions, a list of filters,
named measures, the name of the ranking measure, a top limit of 1 to 500,
and an optional other bucket. Built-in columns are event, template,
environment, service, release, and severity. `RegistryField(id)` resolves the
field ID against the same field list passed to `compile_relation`.
The compiler binds filter operands and finite formula constants as typed
parameters. Text uses hex transport and ClickHouse `unhex` to preserve escapes
and Unicode. JSON fields support the `Exists` predicate.

The result columns are `is_other`, `d0` and optionally `d1`, and one `mN`
per requested measure. The dimension and measure columns follow request
order. The ranking measure sorts descending. Ties sort by the dimensions in
request order, ascending. Nulls sort last. When groups are omitted and other
is enabled, the compiler appends one row with `is_other = true` and null
dimensions. A real null dimension has `is_other = false`.

Global filters apply before grouping. Measure filters apply only to their
aggregate. `Count` and `Rate` accept an optional column and skip nulls when
a column is present. `CountDistinct` uses exact distinct counts and skips
nulls. Sum, average, min, max, and exact percentiles accept numeric columns
and return null when no value qualifies. The compiler treats non-finite
float fields as null and groups both signs of zero together. Rate divides the
qualifying count by the elapsed seconds in the requested nanosecond window.

Formulas use up to 64 typed postfix terms. A formula can refer to earlier
measures by name. Arithmetic uses Float64 and division by zero returns null. The other row merges the aggregate states of
all omitted groups, then evaluates formulas on the merged results. This
preserves weighted averages, exact percentiles, and distinct counts across
groups with overlapping values.

The shared Query IR adapter still needs to map external source, field,
filter, and measure definitions to these typed inputs. It also owns any
previous-period orchestration. The compiler takes one resolved time window.

## Verification

Run the disposable ClickHouse fixture from the repository root with the
pinned Mesh compiler, Docker Compose, and the local
`clickhouse/clickhouse-server:26.3.72.6` image.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/breakdown/fixture/verify.py
```

The fixture checks golden SQL and bindings, rejects malformed typed requests,
and executes the compiled Mesh program against the migration schema as the
dashboard reader. It covers two tenants, parser era changes, pending and
superseded generations, deletion-journal exclusion, and the other bucket.
[Event SQL golden](fixture/two.golden) · [Log SQL golden](fixture/logs.golden)
