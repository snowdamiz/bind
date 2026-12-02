# Bind registry: physical slot assignment (T2.4.3)

A pure Mesh package implementing the storage mapping of sections 5 and 6.
The registry calls it during publication, after the caller has chosen field
IDs and resolved which fields are still live for an event type. There is no
I/O, clock, database, or randomness in this module.

## API

Add `bind-registry-slots` as a path dependency and import `Slots`.

```mesh
from Slots import Field, assign_slots

fn first_publication() do
  let fields = [
    Field { id: "fld_order", name: "order_id", field_type: "string", unit: None, entity_role: "none" },
    Field { id: "fld_amount", name: "amount_usd", field_type: "float", unit: Some("USD"), entity_role: "none" },
    Field { id: "fld_user", name: "user_id", field_type: "string", unit: None, entity_role: "user" }
  ]
  assign_slots([], fields)
end
```

`assign_slots(history, desired)` returns `Result<SlotPlan, String>` (Mesh
spelling `SlotPlan!String`). `history` is the complete allocation ledger for
**one event type**, and `desired` is the complete set of its live fields, in
stable publication/declaration order. The resulting `SlotPlan.history` contains
all prior assignments in their original order, including retired fields,
followed by newly assigned fields in declaration order. Supply that history on
the next publication. `SlotPlan.extra_field_ids` reports all live fields stored
in `extra`, including JSON fields and capacity overflow. `extra_key` returns the
stable field ID for an `extra` assignment (otherwise `None`).

| Field type | Physical slots |
| --- | --- |
| `string`, `enum` (shared pool) | `s01`–`s24` |
| `int` | `i01`–`i12` |
| `float` | `f01`–`f12` |
| `bool` | `b01`–`b04` |
| `timestamp` | `t01`–`t04` |
| `json` | `extra` |

`entity_role` is the caller's resolved classification, not a heuristic over the
field name. It is one of `none`, `user`, or `account`. The first newly allocated
`user`/`account` field must fill `actor`/`account` respectively if that
dedicated column has never been reserved. Both columns are physically String:
only a declared `string` field is eligible, as required by the public EventType
schema and the Postgres registry field constraint. Publication fails if the
first field for an unreserved dedicated column has any other type, even if a
later field in the same publication would qualify. For an enum or numeric
primary ID, the caller must update the parser to emit a normalized string ID
and declare that field as `string` before allocation; the allocator never coerces values or
silently skips the primary. Once the corresponding dedicated column is
reserved, including by a retired field, secondary entities may use their
ordinary typed pools (the shared `s01`–`s24` pool for enums, numeric columns
for numeric fields, etc.) or `extra`. A historical enum assignment on `actor` or
`account` is invalid, even if retired. When persisting a dedicated assignment,
the caller must also supply a valid, non-null registry `entity_id` for that role;
the allocator receives only the resolved role, not the entity's database ID.

After passing the primary gate, if no eligible dedicated or ordinary column
remains, the field goes to `extra`.
The map key is the field ID, never its name. A JSON field always needs the map
because the DDL offers no JSON-typed column. Columns are considered in the exact
order in the table, so a given ledger and ordered publication have a deterministic
result without iterating any map or set for allocation. Reordering new fields
changes who is first; reordering already allocated fields cannot move them.

## Evolution and validation

- The complete ledger reserves both live and retired columns. No ID disappears
  and a column never changes owners. This is stricter than the retention-window
  rule in section 5: this module intentionally has no reclamation operation.
  Reclaiming a column would need durable evidence that no retained row, live
  parser, pinned registry snapshot, or replay can write/read its old meaning.
- A rename updates the stored name but never the ID, type, unit or slot. A
  historical `actor` owner must remain `user`, and an `account` owner must
  remain `account`, even when reactivating a retired field. Reclassifying a
  dedicated owner to another role is rejected rather than retaining a column
  whose meaning contradicts the new role. For other slots, reclassification
  does not move the field; the ledger stores the entity role at allocation
  time, not the current registry metadata. An ordinary historical field cannot
  become the first primary of either role: its storage slot is immutable. Supply
  a distinct eligible primary before that reclassification, or retain an already
  reserved primary in the ledger. Secondary promotions preserve ordinary slots.
  The caller must persist and reconstruct the allocation-time role rather than
  infer it from mutable entity names; ordinary-slot reclassification here does
  not authorize changing the immutable database `entity_id`.
- Removing a field from `desired` marks it retired; reinstating the same ID and
  type/unit restores its original assignment (including `extra`). A field still
  referenced by an older live parser version belongs in `desired`, regardless
  of whether the newest version mentions it.
- A type or unit change under an existing ID is rejected, even when the ID was
  retired. Publish a new ID for the changed field and retain the old assignment.
  The registry caller creates the replacement note linking the IDs and the new
  parser version as required by section 5; allocation itself has no ownership of
  ID generation, version ancestry, or replacement inference.
- Section 5 requires unique field names across the event type, including fields
  still needed by old live parser versions. If an old and replacement field
  would have the same name, include both IDs in `desired` but give the predecessor
  a distinct, stable historical alias (for example, `legacy_duration_ms` for
  the old `duration_ms`). Keep its ID, type, unit, slot and compatible role;
  the replacement may keep the original name. The caller chooses and persists
  the alias across publications, resolves old parser output by field ID without
  rewriting immutable parser versions, and records the alias and both linked
  field IDs in the registry replacement note along with the new parser version.
  The allocator rejects duplicate requested names rather than guessing an
  alias or retiring an old field that is still live.
- Field IDs must match the public `FieldId` pattern
  `^fld_[0-9A-Za-z]{4,64}$`: exactly the prefix followed by 4–64 ASCII
  alphanumerics. This is stricter than the Postgres ID CHECK and applies to
  both requests and all history, including retired entries. Names and supplied
  units are nonempty, unpadded strings without NUL. The complete schema
  validator still owns catalogs such as semantics, PII and unit meaning.
  Duplicate IDs, duplicate live names,
  unknown field types or entity roles, invalid/incompatible historical columns,
  and multiple historic owners of a physical column fail the whole plan.
  Historical retired names may coincide with another field's name, but IDs and
  exclusive slots cannot.
- Treat this result as a publication plan, not a concurrency control mechanism.
  Persist the full ledger and the new schema version in a single serialized
  transaction per event type. The caller must not drop historical assignments,
  mix event types' histories, or use a stale ledger to commit concurrent writes.

## Checks

```sh
meshc test lib/registry/slots
(cd lib/registry/slots && meshc verify . --json)
```

The tests assert each capacity boundary, the shared string/enum family, required
primary string normalization for both roles, dedicated-role compatibility,
secondary enum/numeric fields, strict ID lengths and character boundaries in
requests and history, historical enum rejection on dedicated columns,
reserved columns, overflow reports and map keys, rename/retirement/reactivation,
overlapping parser-version aliases, type/unit changes, invalid histories and
requests, deterministic replay, and the no-reuse property across 24 fixed seeds
of nine successive mixed-type publications (each seeded with valid primaries).
The generated property test checks exclusive ownership over **all** historical
assignments (stronger than checking just live fields), dedicated-owner type
and role, and preservation of the allocation-time role.

The integration onto landed Bind main was qualified locally with
`meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`: all 12
compiled slot tests passed, including the generated histories. The landed
pending-law gate classified all 11 executable result laws as unsupported;
none are proved. See `laws-pending/README.md` for the outstanding obligations.
Hosted qualification of the integrated PR remains required.
