# T2.4.1 — registry schema recovery

**Focused migration gate PASS (2026-12-01).** This receipt covers the base
PostgreSQL registry only, not publication, allocator integration or loader
visibility.

## Source and immutable migration identities

The integrated history at `6459afa605a0cd822415079fd8a4e872e797e668`
contains the registry migration introduced by
`71b20711ce2ff61ce18b4897503007add5cce912` (Recover and verify the
tenant-scoped parser registry schema). Both earliest retained branch refs,
`t3/21a464fb` and `t3/cddb8e4e`, point to
`9155e525b23885a42a95efd52b20c2a6ec14c08d`, whose first-parent history
contains that commit. Git does not distinguish which of these aliases was
the originating branch.

`cmp` against both the original commit and the integrated tree and
`sha256sum` identify the unchanged migration pair:

| File | SHA-256 |
| --- | --- |
| [20261126204539_registry.up.sql](../../db/migrations/postgres/20261126204539_registry.up.sql) | `4a38d1e57121bdb2c2066048895e966aba03c3d42e092d101089a9f8a47cb33a` |
| [20261126204539_registry.down.sql](../../db/migrations/postgres/20261126204539_registry.down.sql) | `ae91d8ca4be1dd0e714f75836b1ee9aa4ad1d7e7629a7fd8c04abb78d9feb649` |

Recovered [verify.py](../../db/tests/migrations/registry/verify.py) and
[verify.sql](../../db/tests/migrations/registry/verify.sql) from the same
task. The driver is now self-contained (the original imported an
unrecovered loader-metadata fixture), retains the integrated history's base
migration cutoff, and checks the pinned digests and unchanged replay history.
The SQL fixture adds checks for immutable unit/entity/source, linked field
identity and aliases, and project deletion cascades.

The global snapshot clock/ledger and per-project bundle table are part of the
canonical base pair and are required by its live-version foreign key. No
later parser-source, snapshot-read, slot-assignment, shape-job/route, or
event-visibility migration or corresponding fixture is included. No tenant
migration or tenant fixture is changed.

## Reproduction and evidence

```sh
python3 -B db/tests/migrations/registry/verify.py
```

Run as a regular user with existing PostgreSQL binaries and Python 3
(`PG_BINDIR` may select the binaries). The fixture initializes a disposable
cluster listening only on a private Unix socket and removes it at exit.
It pre-provisions the historical roles as non-owner, NOBYPASSRLS service
logins and runs the migration as the distinct non-superuser database owner.
The canonical runner applies the migration prefix through T2.4.1 (the
three historical tenant prerequisite pairs and the registry pair); later
changes, including the independent audit-retention migration in #8, are
outside this isolated rollback lane.

Latest actual result on PostgreSQL 16.15 (Ubuntu 16.15-0ubuntu0.24.04.1),
exit 0:

```text
PostgreSQL migrations up to date
PostgreSQL migrations up to date
PASS canonical migration checksums recorded and second run unchanged
PASS forced tenant isolation, immutable field/template/spec history, live versions, reserved slots, clusters, scoped grants and project cascades
PASS rollback and reapply preserves registry behavior
```

The fixture runs the SQL assertions before and after reversing/reapplying
the registry pair. They include two projects sharing names/IDs, scoped
relationships, unscoped owner denial, scoped publication, globally ordered
snapshot identities, concurrent live versions of one template and multiple
templates of one event type, immutable histories (enforced by service-role
grants), a linked replacement and predecessor alias, typed slots reserved
after retirement, cluster counts and sample bounds, and project deletion
cascades without removal of another project's objects or the global
snapshot ledger. The deletion check uses the disposable test administrator
to exercise foreign keys, not to qualify the future deletion authority.

The full two-database migration gate was attempted only through
`t3 fork-exec -- python3 -B tests/migrations/verify.py`. It exited 75
before running tests: this machine is not a forkable E2B or Modal chat.
No local full-suite fallback or installation was attempted.

## Contract review and follow-up

- Sections 5/6: the restored base supports stable typed storage identities
  (positive event/template storage IDs, UInt32-range parser versions),
  mutable display names/metadata, one-time dormant-template attachment,
  immutable match and parser history, linked replacement fields, and
  multiple current releases. The stronger lifetime reservation of non-extra
  slots is conservative under the retention/restore rules. Tenant tables
  use forced project RLS and scoped foreign keys. Deployment must provision
  the intended non-owner roles before applying this migration (the
  historical grants are conditional on role existence); the application
  must establish authorized scope with SET LOCAL in each transaction.
- #43 (T2.4.3) integration must resolve a real storage contract mismatch:
  its pure allocator allows an `enum` primary in `actor`/`account`,
  both physically String in section 6. The canonical field CHECK allows
  dedicated columns only for `string` with a non-null entity ID. Decide
  whether to extend the CHECK in an additive timestamped migration or
  require string normalization before allocating. The canonical
  migration must not be rewritten. This blocks connecting the allocator
  to publication as-is, not restoring the base.
- The canonical ID CHECK permits only an alphanumeric suffix after
  `fld_`; #43 validates a wider opaque-suffix domain (including underscores
  in its examples). Use registry-valid IDs at publication or explicitly
  agree on a broader persistent ID domain and migrate additively.
  The canonical `entity_id` is immutable to routine writers, while #43
  models the allocation-time entity classification and permits some
  ordinary-slot reclassifications. Resolve and persist stable entity-role
  history through a defined publication contract; deriving it from a
  mutable entity name alone is not sufficient.
- Persist the full slot ledger and schema version in one event-type-serialized
  transaction. Include fields required by *all* live parser versions,
  aliased if necessary, rather than retiring an old release's field simply
  because the newest spec no longer uses it. The base SQL can represent
  this but does not itself validate that the JSON of all live specs
  references only compatible fields or matches the immutable template.
  Those checks and user-edit restrictions belong in T2.4.2/T2.4.3.
  Do not recover the historical second SQL allocator as a competing
  decision mechanism for #43.
- The historical snapshot tables are not a loader read API, a complete
  pinned policy/source format, or a backfill frontier/membership
  implementation. Cluster enqueue and expiry, safe snapshot/history
  retirement, and generation/rollup visibility require their own tasks
  and current section 6 qualification; none is claimed by this gate.

No additive schema change is needed for the original T2.4.1 baseline;
the above integration decisions must be resolved before enabling the
dependent features.
