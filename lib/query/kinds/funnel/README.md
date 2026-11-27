# Funnel compiler

`Kinds.Funnel.Compiler.compile_funnel(project_id, range, source, journal, funnel)`
returns `ScopedRelation!String`. The caller passes the authorized event source,
visibility snapshot, and deletion decision under the same project.
[Query relation contract](../../../../docs/gates/query-relation.md)

`FunnelQuery` has a positive `window_ms` and 2 to 32 ordered `FunnelStep` values.
Each step carries a distinct authorized event storage ID and its resolved
registry entity ID and column. Every step must refer to the same entity ID and
use the same built-in column, either `Actor` or `Account`, across its parser
eras. The caller resolves those bindings from the registry. The compiler
narrows the relation to the step IDs and excludes rows with an empty entity.

The query returns `step` and `entities` in ascending step order. `step` is
one-based. `entities` counts each entity once for every step it reached and
is zero when no entity reached the step. The read range is half-open. Within
that range, a path must start at step one, advance at strictly increasing
millisecond timestamps, and end at or before the start plus `window_ms`.
Execute the result with its bound parameters and its project ID as both the
ClickHouse project setting and quota key.

ClickHouse 26.3.72.6 with both `strict_increase` and `strict_once` reports level
one for a start and second step with the same timestamp. When an earlier
start also exists, both modes together keep that valid path open. With
`strict_increase` alone, a newer start can replace the earlier start and lose
that path. `strict_once` also prevents one input row from filling multiple
conditions within a path. [ClickHouse 26.3.72.6 implementation](https://github.com/ClickHouse/ClickHouse/blob/v26.3.72.6-lts/src/AggregateFunctions/AggregateFunctionWindowFunnel.cpp)

Shared Query IR integration still needs to map external event and entity IDs
to authorized bindings, dispatch to `compile_funnel`, and apply the shared
filter and breakdown contract.

## Verification

Run from the repository root with the pinned Mesh compiler and the local
ClickHouse 26.3.72.6 Docker image.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/funnel/fixtures/verify.py
```

The fixture checks the full [golden SQL](fixtures/funnel.sql), bound values,
and Mesh validation errors. It applies the committed ClickHouse migrations
in an isolated Compose project and executes the compiled query as a read-only
dashboard user. The two projects reuse an actor ID to test tenant isolation.
The fixture covers tied timestamps, repeated starts, millisecond window and
range boundaries, both entity columns, pending generations, superseded and
published members, record removal, and whole-project deletion. The local run
returned `[12, 10, 4]` and `[1, 1, 1]` for the two actor funnels and
`[0, 0, 0]` for the deleted project.
