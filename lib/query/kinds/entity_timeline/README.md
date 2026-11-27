# Entity timeline compiler

`Kinds.EntityTimeline.Compiler.compile_entity_timeline(project_id, window,
snapshot, event_ids, journal, timeline)` returns `ScopedRelation!String`.
The caller supplies the authorized project, absolute half-open time window,
resolved event storage IDs, field IDs and parser eras, current visibility
snapshot, and deletion decision. The caller resolves the registry entity to
`TimelineEntity.Actor(value)` or `TimelineEntity.Account(value)` for the
selected events. The instance value must be nonempty.

The compiler wraps the event relation from `QueryRelation.compile_relation`.
Execute the returned SQL with every returned `param_*` binding. Use the
returned project for the ClickHouse project setting and quota key, and
execute with a read-only role. [QueryRelation contract](../../../../docs/gates/query-relation.md)

Rows contain the timestamp, record sequence, event ID, template ID,
environment, service, release, severity, actor, account, and the requested
registry projections `f0`, `f1`, and so on in input order.

- Rows sort by `(ts, rec_seq)` ascending. `page_after` and `page_before`
  are optional, exclusive bounds on that tuple. The cursor uses Unix
  milliseconds and the full `UInt64` record sequence.
- Filters combine with AND. A filter references a built-in column
  (`env`, `service`, `release`, or `severity`) or a field ID in
  `EntityTimeline.fields`. Comparisons and IN use values of the projected
  type. Contains uses a case-sensitive substring on text. Exists checks for
  a non-null value. JSON field comparisons use the stored JSON text.
- The request accepts 1 to 10,000 rows, up to 16 filters, and 1 to 16
  entries per IN filter. A text value can contain up to 1,024 UTF-8 bytes.
  The compiler also checks the combined HTTP bindings and SQL body sizes.

The dashboard API resolves `entity_timeline` Query IR and uses
`compile_timeline_page`. The page compiler uses the shared event filters and
supports ascending or descending reads with an exclusive cursor.
[Dashboard timeline gate](../../../../docs/gates/dashboard-timeline.md)

## Verification

From the repository root, run the fixture with the pinned Mesh compiler,
Docker Compose, and the local ClickHouse 26.3.72.6 image.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/entity_timeline/fixture/verify.py
```

The fixture compares the native compiler output with the golden SQL and
exact parameter values. It then executes the compiler output with
`bind_dash_role` against the migrated ClickHouse schema and drops the
disposable instance and volume. The local run passed input rejection,
actor and account selection, exact paging at equal timestamps, typed
filters, fixed and overflow parser eras, tenant isolation, and generation
and deletion visibility. [Golden SQL](fixture/golden.sql)
