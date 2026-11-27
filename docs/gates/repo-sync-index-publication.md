# Repository sync index publication

Passed on PostgreSQL 17.11 with the native Mesh compiler and runtime at
`61f423a8a32eff8ab929df84c10411b17e5ff088`. The gate uses the application
migrations, the real tree-sitter executable, and a disposable database.

- A fresh-process `Jobs.start` runner published the requested SHA after the
  current-head callback returned that SHA. The push carried a different SHA.
  PostgreSQL contained one manifest, its file index, and the expected call
  site. Resolve staged the file and call site while leaving publication to
  Publish. Replaying publication produced one manifest.
- Unlink and relink during source loading denied the stale cache and parse
  marker writes. Unlink and relink during the head check and a real project
  deletion request both left zero file indexes, call sites, or snapshots for
  the attempted publication. Earlier authorized cache writes use their own
  transactions.
- The same job and target check admitted a current attempt at the
  pre-fetch boundary. A mismatched ref, cancellation, or relink between
  target selection and the check denied admission before the fixture could
  start provider work.
- Cancellation, lease expiry, the previous attempt after recovery, the
  elapsed attempt timeout, and mismatched context identity all denied writes.
  A lease that expired during an admitted write and a deferred manifest
  constraint failure each rolled back the file index, call site, and
  manifest. A concurrent heartbeat hit PostgreSQL's NOWAIT lock and a
  concurrent cancellation waited behind the successful publication.
- The standalone cache schema preserved its seeded row when adopted by the
  migration runner. The worker role needed execute permission on the
  scoped fence only. The gate rejected a different database, a missing Jobs
  schema, the wrong role, a job in another namespace, and mismatched arguments.

The pinned ordinary Jobs context carries the job ID and the `id/run` effect
key but omits the lease token. The fence also matches the attempt number,
worker, version, args, queue, scheduled time, and metadata against the
co-located row. A real snooze and reclaim reused the same attempt number.
The production adapter denied both contexts. Repo sync uses ordinary
retries and preserves Jobs-managed scheduling fields and metadata.

The database clock must show a live lease and an unexpired attempt after
the row lock is taken and again before commit. The lock serializes
recovery and cancellation with publication. The remote branch can move
after the caller's observation. The next sync resolves its new head.

Run both gates from the repository root with the pinned Mesh artifacts,
Rust 1.99.0, and PostgreSQL 17 binaries. The second gate also passed the
mixed-version fixture with a retained v1 parser.
The [repository authority gate](repo-sync-authority.md) passed on the same
compiler and database version.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  RUSTUP_TOOLCHAIN=1.99.0 PG_BINDIR=/path/to/postgresql17/bin \
  python3 services/worker/indexing/tests/verify_publication.py

MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  RUSTUP_TOOLCHAIN=1.99.0 PG_BINDIR=/path/to/postgresql17/bin \
  python3 services/worker/indexing/tests/verify.py --legacy-parser /path/to/parser-v1
```

## Sealed manifest publication

Enqueue `RepoSyncRun.repo_sync_publish_job(revision)` after resolution
finishes. Read the exact current provider ref before opening the publication
transaction. Call `publish_repo_sync_manifest_in` with the original Jobs
context, the current run key, the observed SHA, the sealed inventory and
resolution digests, and one disposition per source ordinal. Indexed sources
carry their resolution hash. Poisoned or excluded sources carry the matching
terminal parser outcome.

PostgreSQL checks the enqueue receipt and live lease and joins the supplied
dispositions to the sealed inventory. It matches the project, repository,
path, blob, grammar and extractor version, then derives file-index IDs in
sealed path order. It commits the immutable manifest and the run receipt in
one transaction. Exact replay returns the same receipt. A legacy snapshot can
be adopted only if its file IDs match the derived manifest in order.

The native Mesh and PostgreSQL 17.11 gate uses real Jobs claims and fixture
resolution outputs. It covers wrong claims and heads, incomplete and
substituted coverage, terminal parser outcomes, receipt replay, a deferred
commit failure, expired leases, and migration rollback. The resolver still
supplies the frozen resolution digest and per-file hashes. Live phase
scheduling and the connect-to-push CallSite gate remain pending.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql17/bin \
  python3 -B services/worker/repo_sync/inventory/tests/verify_manifest.py
```
