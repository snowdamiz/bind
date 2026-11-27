# T9.1 drift reference reader

`DriftReferences.read_drift_references(pool, org_id, project_id, event_id, field_ids)`
returns `DriftReferences!String`. Pass the organization and project from the
drift job and the stable registry IDs from the base call-site resolution.
`field_ids` accepts up to 256 distinct IDs, including retired fields that
belong to the event.

- `event` contains the item and rule IDs that explicitly use the event type.
- `fields` contains one entry per requested field, in request order. Each entry
  contains the item and rule IDs that use that field. The ID lists are unique
  and ordered by ID.
- `alert_filters_event_on_severity` is true when an enabled rule with an explicit
  source for the event uses severity in a query filter or a measure's `where`.
- `deletion_epoch` identifies the deletion snapshot used for the read. The
  analyzer must match it against the index read and use it at publication.

The reader uses a read-only, repeatable-read transaction under `bind_worker`.
It checks the organization and project pair, the active deletion decision,
and row-level security on the tables it reads. The dashboard head supplies the only
`DashboardRevision` examined. An alert rule contributes its current version
only while that version is enabled. The reader covers direct event and field
references in Query IR, ItemSpec configuration, and note bindings. For the
severity fact, the query must name the event type explicitly.

The scan allows up to 1,024 dashboard items and 2 MiB for their serialized JSON,
plus up to 100 enabled rules and 64 KiB per serialized alert query. PostgreSQL
statements have a 1.5-second timeout. Scope, registry, limit, and database errors
return `Err`. An empty successful result means the reader found no matching IDs
within the stated contract.

## Native gate

Run from the Bind root with the pinned Mesh compiler and local PostgreSQL
binaries. The fixture creates a temporary cluster and runs the reader as
`bind_worker` against two synthetic projects in different organizations.

```sh
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgresql/bin \
  python3 services/worker/drift/references/tests/verify.py
```

Passed on macOS arm64 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`
and Homebrew PostgreSQL 17.11.

```text
PASS live heads, historical and uncurrent exclusions, disabled and tombstoned alerts, exact event/field/severity facts
PASS overlapping tenant IDs, wrong organization or field owner, and RLS bypass rejection
PASS item and alert count and byte limits fail explicitly
PASS deletion epoch stamp and deleted-project rejection
```

## Remaining wiring

The drift analyzer needs to call the reader after it resolves the base
template, event, and fields. It owns last-template and policy-protection
decisions. If the reader returns `Err`, keep impact unknown and retry or
report it as unresolved.

The materialized index in §11 still needs a backfill from current heads and
transactional maintenance when dashboard revisions publish or revert and alert
rules are created, edited, enabled, disabled, or tombstoned. The live reader
uses the existing tables and grants.
