# Repository sync authority

Run the gate with the compiler from the `vendor/mesh` pin and the PostgreSQL 17
server binaries. See [Build Mesh locally](../mesh-pin.md#build-locally-on-apple-silicon).

```sh
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgres/bin \
	python3 services/worker/repo_sync/tests/verify.py
```

The gate passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and
PostgreSQL 17.11. It ran the migration over existing links and used
`bind_worker` to resolve targets and write real `repo_snapshots`. It verified
two projects under one installation, a second tenant with the same repository
ID, signed bigint precision, paging, and the exact ref for an explicit job.
It observed row lock waits in both publication orders and checked rollback,
branch changes, unlink and relink, suspension and resumption, repository
removal, revocation, and deletion. The down migration preserved existing links
and snapshots. The test binary and PostgreSQL cluster live in a temporary
directory that the gate removes on exit.

## Worker contract

`decode_repo_sync_args` takes the `args` object from Mesh Jobs. A coalesced push
selects every current tracked ref for the supplied installation and repository.
The webhook ref and SHA are delivery hints. An explicit link job selects its
exact project and ref while the ref remains tracked. Each page orders targets
by project ID and case-sensitive ref. Build the next cursor from those fields
on the last target and continue until the page is empty. Use one read snapshot
across the pages if the caller needs a consistent view of the full set.

Carry each target's authority basis through fetch and indexing. The ref, link,
proof, installation, and deletion epoch determine the basis. Set transaction-local
`bind.org_id` and `bind.project_id` in the final write transaction, then call
`lock_repo_sync_target_in` before any publication writes. Continue on
`Ok(true)` using the same transaction. The locks last until commit or rollback.

The Jobs caller can use `RepoSyncAttempt.lock_repo_sync_authority_in` with the
original Jobs context and selected target. It sets the transaction scope,
checks that the job selects the target, and locks both the repository
authority and the current attempt. Run it in a short transaction before
minting a credential or fetching code. Commit the transaction before making
a provider request. The indexer uses the same check in its write
transactions. [Attempt and publication gate](repo-sync-index-publication.md)

The production composition still needs to resolve the current GitHub head for
each ref, carry the basis into the indexer's final transaction, and register
the `repo.sync` handler. Current-head and durable attempt lease checks remain
part of that composition.
