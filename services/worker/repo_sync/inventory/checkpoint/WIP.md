# WIP · T3.4.5 inventory controller

The branch starts from `6459afa605a0cd822415079fd8a4e872e797e668`. This checkpoint records source inspection. Controller code and fixture changes are pending. The existing checkpoint gate result belongs to the parent commit.

## Resume at the controller

1. Add `repo_sync_inventory_controller.mpl` alongside `repo_sync_inventory_checkpoint.mpl`. Start with `read_inventory_checkpoint(pool, context)` using the original claim. Dispatch on the single returned work variant. Return success immediately for `InventoryStepCommitted` so Jobs reuses the committed receipt without calling either I/O callback.
2. For root work call `RepoSyncInventoryTree.start_inventory_tree`. For directory work call `GithubTree.read_tree` in direct mode and reject truncation. For coverage call `produce_inventory_window` while holding the pinned checkout lease. Capture the verification result before releasing the lease so the error path releases it too. Pass the authorized scope and absolute monotonic deadline to the I/O callbacks. Check the deadline before each provider or checkout call, after external work, and within the write transaction. The callbacks must bound their own blocking calls by that deadline.
3. Call the matching checkpoint write in a short read-committed transaction with the scope key and original context. Expose committed, sealed, deadline retry, and provider or checkout deferral outcomes. `RepositoryTransport` returns `Result<RepositoryResponse, String>` and `GithubTree` replaces transport errors. Preserve typed deferrals across that boundary. A one-slot `Channel<Int>` local to the fresh attempt is one option already used for scoped callback state elsewhere in Bind.
4. Pass `RepoSyncInventoryScope` and `RepoSyncInventorySeal` to a database-only terminal callback inside the seal transaction. Recheck the lease with `lock_repo_sync_lease_in` after that callback. The callback gives the next integration a place to enqueue extraction atomically. The checkpoint returns `InventoryStepCommitted` on seal replay, so the callback must run in the initial seal transaction to survive lost settlement.

## Verify the controller with the existing Jobs fixture

Replace the duplicate work dispatch in `tests/driver/main.mpl` with the controller call. Keep the 50,000-path fresh-process chain in `tests/verify.py`. Count provider and checkout callbacks to prove zero I/O on denied and committed claims. Hold a callback while the gate cancels the job on another session, then verify the write fence rejects the step. Use the terminal callback to prove rollback and retry of both the seal and a test handoff receipt. Also check deadline expiry and lease release after verification failure. [Checkpoint gate contract](../../../../../docs/gates/repo-sync-inventory-checkpoint.md) · [Inventory contract](../../../../../docs/gates/repo-sync-inventory.md)

The shared Mesh checkout below is at the Bind pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. Its local compiler and runtime are present, and the PostgreSQL binary reports 17.11. Use the shared paths for reads and let the gate stage the builds and database in its temporary directory.

```sh
bind_toolchain=/Users/andreyyurlov/.t3/worktrees/bind/t3-9a17ab18
MESHC="$bind_toolchain/.build/local-mesh/meshc" \
MESH_RT_LIB_PATH="$bind_toolchain/.build/local-mesh/libmesh_rt.a" \
BIND_MESH_SOURCE="$bind_toolchain/vendor/mesh" \
PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin \
python3 -B services/worker/repo_sync/inventory/checkpoint/tests/verify.py
```

Protected GitHub transport, extraction and its receipt, startup, publication, the checkpoint migration, and parser packages are separate work. This checkpoint has no native run evidence.
