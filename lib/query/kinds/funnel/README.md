# Funnel compiler

`Kinds.Funnel.Compiler.compile_funnel_options(project_id, range, source,
journal, fields, funnel)` returns `ScopedRelation!String` for one read period.
The caller passes the authorized event source, visibility snapshot, deletion
decision, and resolved registry fields under the same project.
[Query relation contract](../../../../docs/gates/query-relation.md)

`FunnelSpec` carries the relative `window` literal, 2 to 10 ordered
`FunnelStepSpec` values, and global `filters`. Each step contains a resolved
`FunnelStep` binding and its `where_filters`. Every step must use the same
registry entity ID and column (`Actor` or `Account`) across its parser eras.
Multiple steps can reference the same event. The compiler excludes rows with
an empty entity.

Global predicates filter the input to every step. Step predicates apply only
to rows for that step's event and can reference only fields of that event.
Registry fields follow their authorized parser-era projections and are NULL
on rows from other events. The caller can compile each comparison period with
its own `range`.

## Breakdown

Map an omitted or empty IR `group_by` to `None` and a single dimension to
`Some(BreakdownColumn)`. The compiler accepts all six built-in dimensions
and registry field IDs. Include any registry dimension in `fields` with its
authorized event and parser-era bindings.

A qualifying start is a visible, undeleted row in the read range that
passes the global filters and step one's event and filters. A path belongs
to the group value on its qualifying start. Later steps use their own
conditions regardless of their dimension values.

Each group counts an entity once per step, using the deepest path from any
of that entity's starts in the group. The window starts anew for each
qualifying start. An entity that starts in several groups can count in
each. Starts at the same millisecond in different groups can each start a
path, and starts at the same millisecond in the same group count once.
Every path advances at strictly increasing millisecond timestamps.

Grouped rows are `d0`, `step`, and `entities`, sorted by `d0` ascending
with NULL last, then by one-based `step`. `d0` keeps the dimension's
ClickHouse type. JSON fields use their stored text. Non-finite floats
become NULL and both signed zeros share a key. A start with a missing
dimension belongs to the NULL group. Preserve NULL, the empty string,
and the full precision of UInt64 IDs when decoding group keys.
Every group has one row per step, including zero counts. A grouped query
with zero qualifying starts returns zero rows.

## Ungrouped results

The standalone `compile_funnel(project_id, range, source, journal, funnel)`
accepts a `FunnelQuery` with a positive `window_ms` and 2 to 32 distinct
authorized step events.

Both ungrouped entry points return `step` and `entities` in ascending step order. `step` is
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

## Verification

Run from the repository root with the pinned Mesh compiler and the local
ClickHouse 26.3.72.6 Docker image.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/funnel/fixtures/verify.py
```

The fixture checks the three SQL goldens, bound values, and Mesh validation errors.
It applies the committed ClickHouse migrations in an isolated Compose project
and runs each compiled query with `bind_dash_role`, `readonly=1`, and the
project setting and quota key. [Standalone SQL](fixtures/funnel.sql) ·
[Options SQL](fixtures/funnel-options.sql) · [Grouped SQL](fixtures/funnel-grouped.sql) ·
[Grouped query gate](../../../../docs/gates/query-funnel-grouping.md)

The local ARM64 ClickHouse 26.3.72.6 run returned `[12, 10, 4]` and `[1, 1, 1]`
for the standalone actor funnels. The typed filter cases returned
`[14, 11, 4]` with a 1s window and `[14, 11, 5]` with a 2s window. The
same-event steps returned `[5, 1]`, with only the strictly later event
completing the path. Mismatched project scope and whole-project deletion
returned `[0, 0, 0]`. Both paths exercise hidden generations, published
replacements, and record deletion.
