# T2.4.4 — registry snapshot read recovery

**Standalone SQL, compiled Mesh and local D20 gates PASS (2026-12-02).**
Hosted PostgreSQL 18.7/toolchain qualification, independent review and
T2.4.4 loader integration remain pending. This receipt does not mark the
end-to-end loader task done.

## Recovery identity and dependencies

Restacked PR #53 on `main` at
`aab712f180573ddeb6b3069c210e7307252b2c0d`. Canonical registry PR #51
merged at `7f053d2a896ea44abd7c71c073d1801a21bafeb0`, an ancestor
of that base. Both registry and snapshot-read migration pairs retain
their historical bytes; the restack introduces no change to a
previously landed migration.

Recovered [lib/registry/snapshot](../../lib/registry/snapshot/) and the
two snapshot-read migration files from the integrated tree at
`6459afa605a0cd822415079fd8a4e872e797e668`. The read API was introduced in
`fa658623864889d71b28a4d726901b1ba182c188` (cherry-picked from
`601bed6957621dd5f26a0aa591ea1eb60b5ccc6c`, Add the T2.4.4 loader registry
snapshot read API). The gate receipt is new; it was absent from that tree.
`cmp` against both the integrated tree and the introducing commit passed
for both SQL files. SHA-256:

| File | SHA-256 |
| --- | --- |
| [20261126223857_registry_snapshot_read.up.sql](../../db/migrations/postgres/20261126223857_registry_snapshot_read.up.sql) | `42e70b556467234d7b9c4c0432edf9f84034c16cff18f38e8d54194f3d753c4b` |
| [20261126223857_registry_snapshot_read.down.sql](../../db/migrations/postgres/20261126223857_registry_snapshot_read.down.sql) | `8a2b0cecf7b98f0d10c9eaf3ab4d143bcfeba33bc55fad5ec704c574ef540e68` |

- Canonical #51's [base registry pair](registry-migrations.md)
  (`20261126204539_registry`) is byte-identical to both the integrated
  history and local `origin/bind/registry-schema`
  (`f244efd8a61c2806b33abcde28cb9b56660f2847`). It provides
  `registry_snapshot_clock`, the global `registry_snapshots` ledger,
  `registry_project_snapshots(project_id, snapshot_version, bundle)`,
  the publication allocation trigger, forced project RLS and loader
  SELECT grants. The new function uses only the existing ledger and
  bundle table; the Mesh clock read uses the existing clock. Provision
  `bind_loader` before applying migrations (the snapshot function's
  execute grant names it explicitly).
- The earlier historical `20261126223000_registry_parser_spec_source`
  migration adds a nullable exact-source receipt with a CHECK matching
  its JSONB spec. The historical publish gate uses that column, but
  neither snapshot-read SQL nor the read adapter accesses it. Recovery
  of that pair belongs with the publication task, not this task.
  The standalone gate ran successfully without it.
- The original fixture imported
  `db/tests/migrations/loader_metadata/verify.py` and applied the entire
  historical migration set; it registered a stream, acquired a lease,
  called `loader_pin_unit`, and reread `loader_units.snapshot_version`.
  The applicable historical schema includes
  `20261126200502_loader_metadata`, `20261126202000_load_plan`,
  `20261126215254_load_policy` and the later
  `20261126234336_loader_snapshot_sources` /
  `20261127000433_loader_snapshot_frontier` integration. Those loader
  migrations and the old fixture are absent from the parent baseline.
  No substitute schemas, historical publication/slot migrations or loader
  migrations are recovered here. The standalone fixture reads an
  observed historical registry pin, **not** a persisted load-unit pin.

## Reproducible SQL evidence

```sh
python3 -B lib/registry/snapshot/tests/verify.py --sql-only
```

Run as a normal user with existing PostgreSQL server binaries
(`PG_BINDIR` may select them). The fixture owns a disposable loopback
cluster and pre-provisions the service roles with NOBYPASSRLS. It runs
the real migration runner as the non-superuser migration owner, applying
only the three historical tenant prerequisite pairs, canonical #51 and
this exact read pair. It asserts the two canonical pair digests, migration
history entries and unchanged repeat-run history. Actual result on
PostgreSQL 16.15 (Ubuntu 16.15-0ubuntu0.24.04.1), exit 0:

```text
PostgreSQL migrations up to date
PostgreSQL migrations up to date
PASS exact canonical registry and snapshot-read pairs, unchanged migration replay
PASS uncommitted and rolled-back publications do not advance the visible clock
PASS scoped project keys, retirement, changed publications and historical pin reads
PASS loader-only function and enforced project RLS
PASS empty and unchanged reads never select the bundle payload
PASS migration rollback/reapply preserves bundles and removed pins fail explicitly
```

The fixture exercises two projects: initially empty version 1; two live
parser releases at version 2; an unrelated project publication at 3; an
uncommitted version 4 invisible on another connection and rolled back; and
a committed retirement at 4. It confirms the historical pin at 2 is
readable with a newer cache key, the current and empty bundle cases, a
cold cache at the same global pin, tenant isolation and SQL transaction
scope cleanup. It reverses and reapplies the new function migration
without losing the historical payload. A missing global pin fails with
SQLSTATE `P0002`.

**Fetch isolation:** within a rolled-back privilege probe the loader
retains SELECT on the key columns but loses SELECT on the bundle column.
It can read an empty pin, a same-version cached key, the same project key
after the other project publishes, and the latest exact key. Cache-miss
and changed-project-version reads fail with `42501` under those grants.
This demonstrates that PostgreSQL does not execute the payload SELECT on
unchanged or empty reads (not merely that it returns NULL instead of the
payload). It does not measure the loader's polling calls or compilation.

On 2026-12-02, the same SQL-only fixture passed on Homebrew PostgreSQL
17.11 using a newly initialized disposable cluster on an ephemeral
loopback port. A second isolated run selected all seven PostgreSQL
migration pairs in the restacked tree via the fixture's `REQUIRED`
tuple (including the landed callsite index and audit retention pairs);
the real migration runner applied and replayed them, and all six
assertion groups shown above passed again. No shared database was used.

## Mesh laws and compiled tests

Run the full standalone lane with the exact recorded Mesh compiler:

```sh
PG_BINDIR="$(pg_config --bindir)" MESHC_BIN=/path/to/meshc \
  python3 -B lib/registry/snapshot/tests/verify.py
```

It first runs `meshc verify . --json` from the package, then
`meshc test` on the cache regression and the explicitly selected
database integration test, followed by the SQL privilege/migration
probes. [mesh.toml](../../lib/registry/snapshot/mesh.toml)
registers the active `laws` root. [cache.law](../../lib/registry/snapshot/laws/cache.law)
states the expected result for the actual `needs_refresh` and
`usable_cache_key` functions over Int/Bool inputs; the latter is used by
`read_at` when scoping a cache hint. The
[compiled regression tests](../../lib/registry/snapshot/tests/cache.test.mpl)
cover cold and ready caches, equal/newer/older observations, gaps, invalid
or boundary IDs and versions, and integer extrema. The
[Mesh DB test](../../lib/registry/snapshot/.integration/registry_snapshot.test.mpl)
retains the historical project's scoped cache, rollback, release,
retirement, historical read and connection-reuse checks.

The initial recovery (2026-12-01) could not execute Mesh because the
compiler was absent. On 2026-12-02, the restack built the exact clean
submodule `f8050490b4c5729505fa6028deaa2dd2607fb789` using Rust 1.99.0,
LLVM 21.1.8 and `cargo build --locked -p meshc -p mesh-rt -p mesh-test-rt`
(Apple Silicon debug build). The resulting compiler reported
`meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`.

The first actual verification reported P0201 on the comma-separated
import in `cache.law`. The pinned law grammar expects one import per
statement. Splitting the imports fixed parsing; neither law body nor
the Mesh implementation changed. The dedicated gate then exited 0
against disposable PostgreSQL 17.11:

| Check | Result |
| --- | --- |
| `needs_refresh` | verified, native_checked |
| `usable_cache_key` | verified, native_checked |
| Cache regression file | 2 passed |
| Compiled Mesh database integration file | 1 passed (committed clocks, scoped bundle reuse, retirement and historical pin reads) |
| PostgreSQL scope, no-payload-fetch privilege probe and rollback/reapply | PASS |

An additional `meshc verify lib/registry/snapshot --verdict --json`
reported both laws verified with `native_second_checker`. The
repository law gate from the archived main base, run with this same
recorded compiler (base and candidate pins are identical), inventoried
the base outside the candidate and passed the candidate check with
`--baseline`. Both existing base laws (health port and OTLP retry)
were preserved without changes. The new snapshot package has no base
law; both active snapshot laws verified. No law-change exception or
pending-law relocation was needed.

The repository's hermetic `scripts/ci/test-mesh` also passed locally
with this compiler: six test suites, 62 named tests, plus compilation
and execution of the parser dependency consumer. The database-required
test is separate from that count.

## Section 5/6 contract and remaining acceptance

- A global pin and a project publication key are different identities.
  The base trigger locks the singleton clock through the publication
  transaction to serialize allocation in commit order. On an authoritative
  consistent database, polling sees committed global versions only.
  The caller must never treat a lower clock after failover/restore as
  permission to regress a new unit's pin.
- A ready project must skip bundle resolution altogether on an equal
  global clock; an advancing clock may still resolve the same project
  key and need no payload fetch or recompilation. A cold/evicted cache,
  failed refresh, new project or historical replay is a legitimate
  read without a new global publication. Readiness must be recorded
  only after a successful read (including Empty/Unchanged) and any needed
  compilation. The polling predicate expresses this forward refresh
  decision, not a claim fence or a replacement for cache validity.
- Under section 6 the lease-fenced claim pins one global version for
  every member project, using the newest version the loader has without
  stepping back across claims, restart or takeover. It may skip a
  version; the frontier for every V is the first unit's first rec_seq
  whose pin is at or above V, including heartbeat/empty units. Historical
  reads for a saved unit may use lower pins but must not modify the
  forward cache readiness or repin the unit. Persist and reuse the
  pinned policies, parser/source data and prepared manifest; keep the
  live deletion authority separate. Retain matching project bundles
  and pins for all referenced units, repairs, generations and retained
  backup chains. Otherwise a removed bundle might appear to be Empty
  even with a surviving global ledger entry.
- Actual T2.4.4 acceptance needs the real loader poll/actor and claim
  path: count resolution calls and payload fetches with repeated equal
  clocks, unrelated and related publications, failures and cold caches;
  prove atomic ready-bundle swaps with no dropped records; persist a
  load-unit pin and exercise replay/takeover without regression, including
  skipped versions and correct durable frontiers. These effects, and
  the current section 6 retention/policy/manifest protocol, are not
  implemented or qualified by this standalone read package. Keep the task
  pending until the integration and pinned Mesh verifier/tests pass.

The database-required Mesh test lives in `.integration/` so the hermetic recursive regression suite does not try to open an absent database. The dedicated fixture runs this exact file explicitly with its disposable loopback database; it cannot silently skip it.
