# Parser registry

## Assign a storage slot

Before publishing a new field, call `registry_assign_field_slot` as `bind_api`
or `bind_worker` inside the authorized project transaction. Pass the stable
project, event type and field IDs, name, type, and declared field metadata.
The function chooses the first available slot for the type and persists it
on the field. Pass `p_entity_slot` as `actor` or `account` when the caller
has classified a string field with a registered entity of that kind.

The returned row has `slot`, `overflow`, and `created`. A retry with the
same field ID and storage identity returns the original slot with `created`
false. Renames use the existing field ID. Retired fields keep their slot
reservation. The registry reports `overflow` when the field uses `extra`.
The PostgreSQL registry stores JSON fields in `extra`.

```sh
PG_BINDIR=/path/to/postgres/bin python3 -B db/tests/migrations/registry/verify_slots.py
```

## Validate and publish

`Publish.publish_draft` takes ParserSpec JSON and returns the committed registry
snapshot version. Bind `PublishTarget` to the authorized project, template, event
type, origin, status, and release commit. Register the template and field IDs
before calling it. The gate compares the draft with the registered match
pattern, source, and field types, units, and PII classes. The target authorizes
the version-specific `valid_from_commit`.

Pass a stable `ParserContext` for test data. The default context uses 1970 for
yearless timestamps. Use synthetic HMAC keys when testing hash transforms.
Supply the trusted ClickHouse endpoint and backfill login in
`PublishClickHouse`. Queries evaluate only the supplied test row, with
`SQL_bind_project`, the project quota key, and a read-only request.

Each test must match in Mesh and satisfy its `expect` entries. A null
expectation accepts missing, dropped, or mask-redacted fields. For
SQL-supported specs, ClickHouse must agree with the full Mesh result,
including field statuses and details. The gate accepts
`unsupported_json_hole` for a validated balanced JSON hole in a text pattern
or an object message pattern.

The write transaction rechecks registry authority and publishes the immutable
version with its live membership and project snapshot. Each bundle has a
`specs` array of ParserSpec JSON strings ordered by template and version. The
`spec_source` column preserves the exact text for replay, including signed
zero and numeric exponent spelling. The `spec` JSONB column supports registry
constraints and metadata queries. Existing live versions with no
`spec_source` contribute the stored JSONB text. Repeating the same live
version and exact source returns its original snapshot without rerunning
ClickHouse tests. The replay still checks current registry authority.

## Verify with disposable databases

Run the fixture with the pinned Mesh compiler, local PostgreSQL tools, and
Docker. It starts both databases and stops them on exit.

```sh
MESHC_BIN=/path/to/meshc PG_BINDIR=/path/to/postgres/bin \
  python3 -B lib/registry/tests/verify.py
```

The fixture covers typed parity, refusal of a draft whose second test fails,
source and tenant checks, both balanced JSON-hole paths, concurrent publishes,
and rollback after the database suppresses the live membership insert. It also
captures a current runtime divergence. Casting the float value 2 to a string
gives `"2.0"` in Mesh and `"2"` in ClickHouse. The publish gate refuses the draft.
