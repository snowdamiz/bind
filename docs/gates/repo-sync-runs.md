# Durable repository sync authority

Run with the native Mesh compiler and runtime from the Bind pin and with
PostgreSQL 17 binaries.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql17/bin \
  python3 services/worker/repo_sync/tests/verify_runs.py
```

The gate builds in a temporary directory and runs the real Jobs migration and
a fresh-process handler against a disposable loopback PostgreSQL cluster. It
uses fixture SHA responses for the provider observations.

## Result

Passed on PostgreSQL 17.11 with Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088`. The gate verified the original
Jobs namespace and lease, exact ticket scope, a delayed observation, and
same-head replay across reordered tickets. It exercised cancellation and
supersession at the phase and publisher locks, including a cancellation
waiting on publication in PostgreSQL. It verified transactional rollback of
the manifest and receipt on a deferred constraint failure, historical receipt
lookup, and incremental base selection. Separate tenant links with the same
repository ID stayed isolated, and project deletion, unlink, uninstall, and
migration rollback exercised the retention rules. The existing repository
authority and index publication gates also passed on the same toolchain.

## Worker contract

Use `RepoSyncRun` with a `bind_worker` connection to the application
database that hosts the original `bind-github` Jobs namespace. Run the
`_in` APIs inside short, read-committed transactions.

1. Resolve the live target with `RepoSyncAuthority`. Pass it and the original
   Jobs context to `reserve_repo_sync_observation_in` and commit. Fetch the
   exact ref head from the provider after that commit.
2. Pass the original context, ticket, provider SHA, and extractor version to
   `admit_repo_sync_observation_in` in a new transaction. `None` means a
   newer ticket already took precedence. Otherwise, use the returned revision
   for durable phase work. A new ticket for the same current head, link basis,
   and extractor version returns the same revision and current state. It also
   advances the ref watermark so an earlier observation cannot displace it.
   A first result from an older ticket can reuse the matching current
   revision without changing the watermark. A ticket binds one head and
   extractor result to the reserving attempt.
3. A phase handler fences its own Jobs attempt and uses
   `lock_repo_sync_phase_in` before writing for the revision, in the same
   transaction as those writes. Admission of a different revision supersedes
   an active run. `cancel_repo_sync_run_in` sets a terminal state for the exact
   current active revision. A same-head replay returns that cancelled revision.
   A different observed head, authority basis, or extractor version can start
   a new revision.
4. The publisher reads the exact provider head immediately before its write
   transaction. Use `lock_repo_sync_run_in` to get the current revision and
   hold its lock through commit. On an active revision, verify the sealed
   inventory and resolution inputs, derive the complete ordered file-index
   IDs from that coverage, write the manifest, and call
   `accept_repo_sync_manifest_in` in the same transaction. The call compares
   the provider SHA against the locked revision and compares the actual
   manifest against those IDs before it persists the receipt and both
   digests. Local locks serialize authority changes through commit. GitHub
   can move the ref after the provider read.
5. After an uncertain commit, `read_repo_sync_receipt_in` resolves acceptance
   by exact revision, including after a newer run becomes current while the
   recorded authority is still valid. The next run pins the newest accepted
   revision on the same ref, basis, and extractor version as its incremental
   base. An existing snapshot can be reused after the publisher verifies
   its exact file IDs against sealed coverage. An existing snapshot alone
   supplies no receipt or incremental base.

The application migration role owns the tables. The worker executes the
scoped entrypoints and has no direct access to the run, observation, or Jobs
tables. A link-generation change or project deletion invalidates old
authority and base selection. GitHub link removal cascades the durable ref
history. Uninstall also removes the linked index data through the existing
repository anchor.

The observation driver composes reservation, the provider lookup, and admission
with the push cursor and inventory handoff. [Driver contract and gate](repo-sync-observation-driver.md)
