# Parser registry

## Assign a storage slot

Publication consumes registered authority; it does not allocate fields or
slots. For new fields, the caller uses
[`Slots.assign_slots`](slots/README.md) (T2.4.3) with the complete historical
ledger and resolved entity roles, then persists the authorized assignment.
The caller supplies the non-null entity ID for a dedicated `actor`/`account`
string slot. Secondary entity fields retain their ordinary typed slots.
The gate never changes registered field IDs, names, types, units, roles,
slot ownership, or retirement state; allocation and schema evolution are
separate operations. Preserve all old live parser field identities when a
new version replaces a field. Neither the historical SQL allocator nor
staged drift publication is part of this package.

## Validate and publish

`Publish.publish_draft` takes ParserSpec JSON and returns the committed registry
snapshot version. Bind `PublishTarget` to the authorized project, template, event
type, origin, status, and release commit. Register the template and field IDs
before calling it under the scoped registry writer role. The gate compares the draft with the registered match
pattern, source, and field types, units, and PII classes. The target authorizes
the version-specific `valid_from_commit`.

Pass a stable `ParserContext` for test data. The default context uses 1970 for
yearless timestamps. Use synthetic HMAC keys when testing hash transforms.
Supply the trusted ClickHouse endpoint and backfill login in
`PublishClickHouse`. Queries evaluate only the supplied test row, with
`SQL_bind_project`, the project quota key, and a read-only request.

Each draft must carry at least one test. Every test must match in Mesh
and satisfy its `expect` entries before any SQL request. A null expectation
accepts missing, dropped, or mask-redacted fields (or an actual JSON null).
An Int64 expectation is compared exactly from the JSON number token or a
canonical decimal string; floats compare binary64 bits, including signed
zero. The historical gate's structured JSON comparison uses decimal value
equality and structural comparison, not binary64 conversion. This gate
does not settle the open cross-runtime JSON-number, scale operand, or
timestamp range decisions. Duplicate JSON members in draft documents are
rejected rather than silently changed by JSONB storage.

For SQL-supported specs, every embedded test must also agree with the full
Mesh result on the real ClickHouse expression, including unasserted field
statuses and details. The only allowed compilation refusal is
`unsupported_json_hole:` for an independently validated balanced JSON hole
in a text or object message pattern. A JSON-typed field alone is not an
exemption. Compilation failures, request failures and any disagreement
refuse publication.

The write transaction rechecks registry authority and publishes the immutable
version with its live membership, publication time and project snapshot.
Repeating the same live
version and exact source returns its original snapshot without rerunning
ClickHouse tests. The replay checks current registry authority and accepts
the PII declaration from the stored source if the registry class has changed.
New versions must advance; a deleted live membership cannot be recreated by
replaying an old version. No write to immutable specs or older snapshots is
permitted. Any error within the write transaction must roll back attachment,
spec, membership, snapshot, and the snapshot clock.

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

The hermetic compiled tests and active publication law root do not require
databases:

```sh
meshc test lib/registry
(cd lib/registry && meshc verify . --json)
```

The [active law candidates](laws/README.md) require a recorded-toolchain
verdict. Additional result/collection/String-domain obligations are in
[`laws-pending/`](laws-pending/README.md).

Run the fixture with the pinned Mesh compiler, local PostgreSQL tools, and
Docker, with the digest-pinned ClickHouse image already cached. The explicit
`--allow-local-run` flag authorizes these disposable local databases; the
fixture starts both and stops them on exit. The native integration
driver is a separate package at `tests/publish`; it is not a recursive
`.test.mpl` database test.

```sh
MESHC_BIN=/path/to/meshc PG_BINDIR=/path/to/postgres/bin \
  python3 -B lib/registry/tests/verify.py --allow-local-run
```

The fixture uses `bind_worker` to publish and `bind_loader` to read pinned
bundles. It checks exact metadata for live and retired field references, IDs
above JavaScript's safe integer range, tenant isolation with shared text IDs,
legacy bundles, receipt replay after PII changes, and rollback after a missing
field or a suppressed membership insert. It also covers typed parity, failing
expectations, source checks, both balanced JSON-hole paths, and concurrent
publishes. It requires actual SQL parity on two passing args tests, and
rejection of the historical float-to-string discrepancy on the second
test of a separate draft (Mesh expects `"1e+21"`).

For PostgreSQL-only inspection of the exact migration pairs and production
SQL statements, separately run:

```sh
PG_BINDIR=/path/to/postgres/bin python3 -B lib/registry/tests/verify.py --postgres-only
```

This mode does not run Mesh or ClickHouse and is not a pass of the gated
publication task. See [the gate report](../../docs/gates/registry-publish.md)
for qualification status.
