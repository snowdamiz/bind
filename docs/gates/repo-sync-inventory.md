# Durable repo sync inventory and chunk plan

Run the gate against the compiler and runtime from the Bind Mesh pin and
PostgreSQL 17.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  BIND_MESH_SOURCE=vendor/mesh PG_BINDIR=/path/to/postgresql17/bin \
  python3 services/worker/repo_sync/inventory/tests/verify.py
```

## Result

Passed on PostgreSQL 17.11 with Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088`. The gate verified exact Jobs
and manifest receipts, tenant and authority changes, concurrent cancellation,
conflicts, missing coverage, empty coverage, and rollback. It also exercised
both chunk limits and sealed an inventory at exactly 50,000 paths and 2 GiB.
The existing durable run gate passed on the same toolchain.

The scope fixture runs the observation and inventory handlers in native Jobs
fresh processes. It verifies that admission commits the real inventory enqueue
and that the inventory handler derives the second tenant's scope from the
claim. A page write on a separate connection verifies that the scope lookup
released its locks. The gate uses a database marker in place of checkout I/O
and checks that forged args and receipts, a foreign namespace, an expired or
cancelled lease, and a cancelled or superseded revision cannot reach it. It
also checks role denial and scope restoration.

## Inventory phase

Use `RepoSyncInventory` with a `bind_worker` connection to the application
database. Run the `_in` calls inside short, read-committed transactions. Use
`RepoSyncRun.repo_sync_inventory_job(revision)` to enqueue a job in the
`bind-github` namespace when admitting the revision. The observation driver
commits this job in the same transaction as admission. The specification uses worker
`repo.sync`, version 1, queue `github`, args
`{"phase":"inventory","revision":<revision>}`, and request key
`repo.sync.inventory.v1/<revision>`.

Before opening a checkout, reading files, or making HTTP requests, call
`RepoSyncInventory.read_repo_sync_inventory_scope(pool, context)` with the
`bind_worker` application pool and the original context string from Jobs.
The reader opens and commits its own short read-committed transaction. It
derives `RepoSyncInventoryScope` from the committed request receipt and
the current active revision. The scope contains the `RepoSyncRunKey`,
installation and repository IDs, ref, link generation, deletion epoch,
admitted head SHA, and extractor version.

Start checkout I/O only after `Ok(scope)` and use the admitted head SHA.
PostgreSQL checks the target, current revision, and exact live claim in
that order. The successful read establishes authority at lookup time.
Pass `scope.key` and the same original context to every page write and
seal. Each write rechecks its fence in its own transaction, including
cancellation or supersession that occurs after the read. A retry within
the same effect key can resume with its newly claimed context. A snoozed
attempt or an operator retry that changes the Jobs run number fails the
fence.

Write up to 200 entries and 2 MiB of JSON per page. A page contains paths and
either a canonical lowercase Git blob SHA and byte size or a policy reason.
An exact duplicate within or across pages is a successful replay. PostgreSQL
rejects conflicting metadata for the same case-sensitive path and different
sizes for the same blob. A sealed revision accepts only exact page and seal
replays while the phase still holds authority. The tables follow the existing
run's retention through its foreign key.

## Coverage contract

The checkout producer must derive the complete candidate set from the
admitted commit. Include every path considered for source indexing or
resolver inputs, including candidates removed by policy. For each retained
path, the producer verifies regular-file identity, byte size, and the Git
blob SHA against the pinned tree. Only the producer can attest to tree
membership, checkout completeness, and reasons that require inspecting Git
metadata or file contents. Walks of a filtered archive can omit candidates.
The producer reconciles those omissions with a commit-pinned enumeration
before it sends the expected count and digest. A partial tree response, an
unreadable candidate, or an unverifiable blob leaves the inventory unsealed.

PostgreSQL checks equality with the supplied count and digest. It applies
path-based policy and bounds, assigns the plan, and commits the seal and
plan together. The producer computes its expected coverage independently of
the persisted pages. An explicit empty enumeration seals with count zero
and the SHA-256 of the empty byte string.

The closed exclusions are `ignored_directory`, `unsupported_path`,
`non_regular`, `file_too_large`, and `line_too_long`. The path policy
follows the existing archive's retained names and ignored directories.
Retained source files have a 512 KiB limit. Retained auxiliary files,
including `tsconfig.json`, use the archive's 1 MiB limit. Auxiliary files
contribute to coverage and bytes and carry no source chunk number. Excluded
paths contribute to coverage and entry count. The producer attests that
each size or line exclusion meets the corresponding limit. The parser's
line policy counts up to 2,000 Unicode scalar values between LF bytes
and omits an optional trailing CR.

The inventory caps the complete reported set at 50,000 paths, including
exclusions, and caps retained bytes at 2 GiB. The checkout producer applies
the archive's 4 GiB limits on compressed and expanded bytes, the
100,000-directory limit, and the expansion limit of 200 times compressed
bytes plus 16 MiB.
PostgreSQL rejects any page that would cross an inventory limit.

## Coverage producer

Call `start_inventory_tree` in `RepoSyncInventoryTree` with the admitted
commit and authorized repository transport. For a truncated recursive
response, persist the returned checkpoint and call `advance_inventory_tree`
with a request budget. The returned checkpoint advances the pending
directory cursors. A truncated direct response fails the attempt.

Once `inventory_tree_complete` returns true, call `produce_inventory_page`
in `RepoSyncCoverage` with a checkout for the same repository and commit.
Begin at offset zero and advance by the returned entry count. A page checks
at most 200 paths and reads at most 20 MiB of candidate file bytes. It can
end earlier to fit the inventory store's 2 MiB JSON bound. The producer
rejects source bytes that fail UTF-8 decoding because the line policy
requires Unicode scalars and the inventory has no exclusion for invalid
encoding.

Persist the tree checkpoint and each producer coverage slice under the
admitted run's authority. A page contains inventory inputs for PostgreSQL
and a serializable coverage slice with the canonical rows and their digest.
Fresh attempts can open the same pinned checkout and continue from their
saved offset. Once all pages have committed, pass their slices in offset
order to `finish_inventory_coverage` and pass its count and digest to the
inventory seal. The producer reconstructs the expected digest from its own
slices. The tree checkpoint and slices contain metadata only.

Run the producer gate with the same pinned compiler and PostgreSQL:

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql17/bin \
  python3 -B services/worker/repo_sync/inventory/producer/tests/verify.py
```

The gate passed on the Mesh pin and PostgreSQL 17.11. It verified the
database receipt after a Jobs lease recovery, exact byte identity, and
matching digests across page sizes and both tree walks. It also verified
that missing and same-length forged content leave the inventory unsealed.

## Digest and consumers

Sort unique entries by the raw UTF-8 bytes of the path. Each line starts
with the lowercase hex SHA-256 of the UTF-8 path and a colon. For a
retained file, append the lowercase Git blob SHA, a colon, and the decimal
byte size without padding. For an exclusion, append its reason code. End
each line with one LF byte. The coverage digest is the lowercase hex
SHA-256 of these concatenated ASCII lines. The inventory digest is the
lowercase hex SHA-256 of this ASCII string, with no trailing newline.

```text
bind-repo-sync-inventory-v1:<revision>:<head_sha>:<extractor_version>:<coverage_digest>
```

The seal assigns one-based ordinals in the same UTF-8 order. Read coverage
through `read_repo_sync_inventory_page_in` with the seal digest and the
last ordinal, starting at zero. Read source chunks through
`read_repo_sync_inventory_chunk_in` with the digest and one-based chunk
number. The plan fills each chunk in source-path order until adding the
next file would exceed either 200 files or 20 MiB. A seal with zero source
files has zero chunks.

Read APIs lock the scoped run. They expose a sealed current active revision
or an exact historical accepted revision whose manifest receipt carries the
same digest. A chunk or manifest writer holds its own live Jobs fence and
the current run lock in the transaction that writes its results. A manifest
writer reads every coverage page, proves the disposition of each source
entry, derives the ordered file-index IDs, and passes the inventory digest
to the existing manifest acceptance API in that transaction. Manifest
acceptance still relies on that caller to establish coverage, as described
in the run contract. [Durable repository sync authority](repo-sync-runs.md)
