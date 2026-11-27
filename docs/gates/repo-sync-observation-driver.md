# Trusted repository sync observation driver

Run with the compiler and runtime from the Bind pin and with PostgreSQL 17
server binaries. [Bind Mesh toolchain](../mesh-pin.md)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql17/bin \
  python3 -B services/worker/repo_sync/tests/verify_driver.py
```

## Result

Passed on PostgreSQL 17.11 and Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture builds the driver and runs
a real `bind-github` Jobs consumer in fresh-process mode. The head and inventory
callbacks are synthetic. The application migrations, role grants, leases, and
transactions are real. The fixture checks these outcomes.

- Connect reads its exact project and ref. A push pages the live targets for its
  installation and repository. Admitted heads come from the reader callback.
  A governor deferral and runner restart resume the original job at the first
  unfinished ref.
- The committed ticket is visible while the provider read is paused. Concurrent
  same-head observations share one inventory intent. A later ticket prevents an
  older observation of a different head from writing a run or inventory intent.
  Replays of the same push context respect the committed cursor.
- Revocation while reservation is waiting blocks provider dispatch. Revocation
  after reservation blocks admission. A mismatched provider ref, another Jobs
  namespace, and a provider result after its deadline fail the attempt.
- A deferred PostgreSQL error rolls back the run, inventory intent, and cursor
  update. A fresh attempt resumes at the failed ref. Repository removal deletes
  its cursors, and the cursor down migration preserves the run schema.

The repository authority, run authority, GitHub head reader, and index
publication gates also passed on the pin. [Authority gate](repo-sync-authority.md) · [Run gate](repo-sync-runs.md) · [Head reader gate](github-repo-sync-head.md) · [Index publication gate](repo-sync-index-publication.md)

## Handler contract and placement

Call `RepoSyncDriver.observe_repo_sync_job` from the trusted `repo.sync` v1
handler with the original Jobs context. Use read-committed transactions as
`bind_worker` in the application database that holds the `bind-github` Jobs
rows. Place the handler on the worker that has scoped GitHub access. Keep source
fetching and extraction on their existing worker paths. [Driver source](../../services/worker/repo_sync/repo_sync_driver.mpl)

The reservation transaction checks the live job and target before provider work.
The trusted `read_head` callback receives the selected target and an absolute
monotonic deadline in nanoseconds. Enforce the remaining time in the transport.
Map the exact branch response to `ObservedHead` and the governor's UTC retry
deadline to `HeadDeferred`. Return `HeadUnavailable` only for an intentional
skip of this ref. The job envelope's ref and SHA are push delivery hints. A
revocation can race with a provider request after reservation commits. The next
transaction checks authority again before writing.

Use a caller deadline that leaves time for the final write and Jobs settlement.
Each read gets the lesser of the remaining caller budget and
`provider_timeout_ms`. The driver returns the database connection to its pool
before calling the reader. Each database transaction uses separate PostgreSQL
limits of 500 ms for lock waits, 3 seconds per statement, and 5 seconds per
transaction.

For an active revision, `inventory_write` receives a typed
`RepoSyncInventoryHandoff` with the authoritative run and a stable
`repo.sync.inventory:v1:<revision>` request key. Supply one parameterized,
idempotent write to the first inventory phase. Mesh keeps the affine `PgConn`
in the driver, which executes the write on the admission transaction and checks
the origin lease again before commit. The callback prepares the statement and
parameters. Attach only trusted code that does no external I/O or transaction
control inside this callback. The inventory handler will need its own Jobs
lease and `lock_repo_sync_phase_in` before writing phase results.

The push cursor records the last finished `(project_id, git_ref)` against the
original Jobs effect key. The cursor commits with each target's disposition.
Handle `SyncRetryAt` using Jobs `retry_after` so the retry keeps the effect key
and gets a fresh attempt number. Each retry counts toward the job's attempt
limit. The attempt fence denies snoozed jobs on this pin. Pages read live
authority. A target added before the saved cursor is
eligible on a subsequent push or reconciliation. A cursor follows the repository
link at its saved position. If that link disappears, a retry restarts its scan
over the remaining authorized targets. Cursor rows persist with their links
after Jobs settlement.

## Activation limits

The production consumer remains disabled. Activation requires the protected
GitHub transport adapter, a durable inventory writer and handler, and a composed
worker test for the pinned GitHub governor. The driver compiles independently of
both the sync and drift governor specializations, so its native gate qualifies
the driver and the Jobs callback boundary. The pushed `CallSite` update belongs
to the end-to-end index gate after those pieces are wired. [GitHub governor integration](github-repo-sync-head.md#worker-integration)
