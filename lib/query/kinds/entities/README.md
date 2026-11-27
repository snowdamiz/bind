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

The shared persisted IR and JSON Schema integration still need to resolve
registry references and map named measures and sorting to this API. Query
filters, measure-local filters, and formulas depend on shared typed lowering.

## Verification

Run from the repository root with the pinned Mesh toolchain, Docker Compose,
`psql`, and the local ClickHouse 26.3.72.6 and PostgreSQL 18.7 fixture images.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/entities/verify.py
```

The fixture runs three Mesh tests, builds a native executable, and executes
the compiled query with the ClickHouse dashboard read role. The two-tenant
dataset verifies two registered event types, alternate entity slots, fixed and
overflow measure eras, a tied top-one result, and stable results after a registry
rename. It covers pending, unpublished, superseded, journal-excluded, and
whole-project removal. The fixture removes its containers and volumes.
