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
version with its live membership and project snapshot. Repeating the same live
version and exact source returns its original snapshot without rerunning
ClickHouse tests. The replay checks current registry authority and accepts
the PII declaration from the stored source if the registry class has changed.

## Project snapshot bundle

New publications from `Publish.publish_draft` have this JSON shape.

```json
{
  "specs": ["<ParserSpec JSON string>"],
  "storage": {
    "version": 1,
    "parsers": [
      {
        "template_id": "tpl_Example",
        "event_type_id": "evt_Example",
        "parser_version": 2,
        "template_storage_id": "9007199254740993",
        "event_type_storage_id": "9223372036854775806",
        "fields": [{"field_id": "fld_Example", "slot": "s01", "type": "string", "pii": "none"}]
      }
    ]
  }
}
```

- `specs` and `storage.parsers` are ordered by template ID and parser version.
  Each entry in `storage.parsers` corresponds to the spec at the same index.
  Several live versions of one template can appear in the same bundle.
- `specs` holds exact `spec_source` text, including whitespace, signed zero,
  and exponent spelling. A legacy parser row with no `spec_source` uses the
  text of its stored `spec` JSONB value.
- `parser_version` is a JSON integer. The two storage IDs are positive
  PostgreSQL `bigint` values encoded as decimal strings. Read them with
  integer precision when projecting ClickHouse `template_id` and `event_id`.
- `fields` contains the exact IDs referenced by that parser version in spec
  order. Each entry carries `slot`, `field_type` as `type`, and `pii_class` as
  `pii` from the project and event type's registry. Retired fields remain
  addressable by ID. The PII class can reflect a registry change made after
  the spec was first published.

The project advisory lock serializes publishes. The bundle insert reads live
membership, specs, and storage metadata from one PostgreSQL statement snapshot.
If any referenced field lacks a matching registry row, the publish rolls back.
`RegistrySnapshot.read_at` returns the stored body for the selected pin.
Historical bundles published before this format can contain only `specs`.

## Verify with disposable databases

Run the fixture with the pinned Mesh compiler, local PostgreSQL tools, and
Docker. It starts both databases and stops them on exit.

```sh
MESHC_BIN=/path/to/meshc PG_BINDIR=/path/to/postgres/bin \
  python3 -B lib/registry/tests/verify.py
```

The fixture uses `bind_worker` to publish and `bind_loader` to read pinned
bundles. It checks exact metadata for live and retired field references, IDs
above JavaScript's safe integer range, tenant isolation with shared text IDs,
legacy bundles, receipt replay after PII changes, and rollback after a missing
field or a suppressed membership insert. It also covers typed parity, failing
expectations, source checks, both balanced JSON-hole paths, and concurrent
publishes. The gate refuses a draft that casts the float value 2 to a string
because Mesh returns `"2.0"` and ClickHouse returns `"2"`.
