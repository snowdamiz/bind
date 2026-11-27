# Entities query compiler

`Kinds.Entities.Entities.compile_entities(project_id, window, source, journal, query)`
returns `CompiledEntities!String`. The compiled value carries SQL, bound
parameters, the project ID for the read role's tenant setting and quota key,
and the stable registry entity ID.

The caller resolves the entity ID under the same project authorization as the
event source, visibility snapshot, and deletion journal. Each selected event
type needs one registered binding to its reserved `actor` or `account` slot.
The same entity ID can use different slots on different event types. Registry
slots stay reserved on retirement, and the caller resolves currently valid
bindings by ID. [Registry migration](../../../../db/migrations/postgres/20261126204539_registry.up.sql)

`EntitiesQuery.fields` holds the ordered registry fields with their parser-era
bindings. Measures refer to those fields by zero-based index. The compiler
supports count, exact distinct count, sum, average, min, max, exact p50, p90,
p95, and p99 percentiles, and event count per second of the requested window.
Numeric aggregates require integer or float fields. They return null when an
entity has no values for the field.

Results contain `entity_value` and `m0`, `m1`, and subsequent measures in
request order. The compiler drops empty identity values. It ranks by the
zero-based `rank_by` measure in descending order, with nulls last and entity
values in ascending order for ties. It accepts 1 to 32 measures and a limit
of 1 to 10,000 rows. `QueryRelation` supplies the projected columns and the
tenant, time, visibility, and deletion predicates. [Query relation contract](../../../../docs/gates/query-relation.md)

## Typed Query IR options

`Kinds.Entities.Entities.compile_entities_options(project_id, window, source, journal, fields, spec)`
accepts an `EntitiesSpec` and returns `CompiledEntities!String`. Pass an
authorized `RelationSource.EventRows`, the current deletion journal, and the
registry fields resolved for those events. The target is
`EntitiesTarget.Builtin(EntitySlot.Actor)` or `EntitiesTarget.Builtin(EntitySlot.Account)`
for a storage role, or `EntitiesTarget.Registry(ResolvedEntity)` for a registry
entity. `CompiledEntities.entity_id` carries the role name or registry ID.

Use `BreakdownFilter` for query filters and aggregate `where` predicates.
Query filters select the rows for the entity and all of its measures. Each
`where` list affects only its own aggregate. `EntitiesAggregation` supports
row counts, exact distinct counts, numeric aggregates by registry field ID,
and rows per second. Distinct counts accept registry fields, entity roles,
or the six built-in group dimensions. Empty entity roles count as missing.
Use postfix `ScalarFormulaTerm` lists for arithmetic over named measures.
Formula dependencies can appear anywhere in the measure list. Unknown or
cyclic references fail compilation. Division by zero yields null.

The result contains one row per current entity with a nonempty identity.
`first_seen` and `last_seen` are UTC timestamps of the first and last current
events after the query filters. Measures appear as `m0`, `m1`, and subsequent
columns in request order. `EntitiesOrder` sorts on a named measure,
`FirstSeen`, or `LastSeen`, in either direction. An omitted order sorts by
the first measure descending. Null ranks come last and ties sort by
`entity_value` ascending. The typed entry point accepts up to 32 source
events, 1 to 16 measures, and a limit of 1 to 500 rows. The scoped relation
accepts up to 32 projected registry fields.

With `compare_previous: true`, the compiler returns `pm0`, `pm1`, and
subsequent previous measure columns for those same entities. The previous
window has the same duration as the current window and ends at its start.
Both windows are half-open. The current window determines row eligibility,
ranking, and the limit. An entity with zero eligible previous rows has null
previous measures. A previous entity with eligible rows and zero matches for
a measure-local filter has a count or rate of zero for that measure.

## Verification

Run from the repository root with the pinned Mesh toolchain, Docker Compose,
`psql`, and the local ClickHouse 26.3.72.6 and PostgreSQL 18.7 fixture images.
Set `PG_BINDIR` to reuse a local PostgreSQL installation in a disposable data
directory.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/entities/verify.py
```

The fixture runs six Mesh tests, then executes both compilers' SQL in
ClickHouse with the dashboard read role. The two-tenant dataset covers exact
event IDs, parser-era slots, registry renames, visibility, deletion, typed
filters, formulas, ties, seen timestamps, and period boundaries. The fixture
removes its executable, databases, and Compose resources on exit.
