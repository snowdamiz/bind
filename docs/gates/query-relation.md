# Query relation compiler

T5.1.2 uses the same storage-read boundary for event and log query kinds.
An API caller supplies the authorized project, the UTC half-open range,
the current deletion decision, and the registry bindings for the requested
event types and fields. [Query IR and sources](../plan/07-dashboard-primitives.md#the-query-ir)

`QueryRelation.compile_relation` returns a relation SQL body, the authorized
project ID, and the two bound time parameters. Kind compilers aggregate or
project over this relation. They use the built-in dimensions, `ts`, and
`rec_seq`. Event relations expose `actor` and `account`. Log relations expose
`body`. Registry field aliases are `f0`, `f1`, and so on in request order.
Only the relation compiler selects a base table, uses physical slots, or
adds generation and record visibility predicates.

Fields carry resolved `UInt64` event and template IDs. A binding names a
template and parser version and provides an approved fixed slot or the
field's overflow key. Other event types and absent parser eras produce
typed nulls. A stored empty string in a fixed slot retains the storage
value. The current layout has no separate presence bit for string slots.
Event ranges round each nanosecond boundary up to the next millisecond
tick when necessary. Logs retain exact nanosecond bounds.

The caller still owns loading a complete authorized catalog and obtaining
the deletion decision. Read execution uses the relation's project ID for
both the ClickHouse project setting and quota key. Project-wide count
rollups need a separate complete-bucket eligibility check.

## Verification

Run the [native event visibility fixture](../../lib/query/fixtures/event_visibility/README.md).
It compares the compiled relation with the existing visible-event reader
before, during, and after a publication cutover. The same fixture verifies
a field selected from a fixed integer slot in one parser era and from its
overflow key in another. It also exercises journal exclusion, whole-project
deletion, tenant isolation, and the current visibility membership limit.
