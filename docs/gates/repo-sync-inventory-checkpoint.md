# Durable repo sync inventory checkpoint

The inventory handler reads `RepoSyncInventoryCheckpoint.read_inventory_checkpoint`
with the original Jobs context and a `bind_worker` application pool. The lookup
checks the target, revision, and lease, then commits before provider or checkout
work. Use the returned scope and original context for each write.
[Mesh checkpoint API](../../services/worker/repo_sync/inventory/checkpoint/repo_sync_inventory_checkpoint.mpl)

| Work | Handler action |
| --- | --- |
| `ReadInventoryRoot` | Call `start_inventory_tree` for the admitted commit. Commit the result with `commit_inventory_root_in`. |
| `ReadInventoryDirectory` | Read a complete direct listing for the returned `GitTreeCursor`. Commit it with `commit_inventory_directory_in`. |
| `VerifyInventoryWindow` | Open the pinned checkout. Call `produce_inventory_window` with up to 200 entries, then use `commit_inventory_window_in`. |
| `SealInventory` | Call `seal_inventory_checkpoint_in` and use its inventory seal. |
| `InventoryStepCommitted` | Complete the Jobs attempt. |

Run each write in a read-committed transaction. The first receipt remains
`repo.sync.inventory.v1/<revision>` with `{"phase":"inventory","revision":<revision>}`.
Each successful nonterminal write admits `repo.sync.inventory.step.v1/<revision>/<step>`
with the same args plus `step`. The write, receipt, and Jobs wake commit together.
If settlement is lost, a valid retry of a committed step returns
`InventoryStepCommitted`. Repeating the same write under a live lease returns
the same result. A changed replay fails.

The checkpoint stores tree nodes once and assigns UTF-8 leaf offsets after
enumeration. Each page stores its verified entries and producer coverage slice
in one transaction. The seal checks contiguous slices and their hashes, then
compares their aggregate coverage with the inventory entries before assigning
the chunk plan. [Inventory and coverage contract](repo-sync-inventory.md)

## Qualification

Run the gate with the Bind Mesh pin and PostgreSQL 17 server binaries.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  BIND_MESH_SOURCE=vendor/mesh PG_BINDIR=/path/to/postgresql17/bin \
  python3 -B services/worker/repo_sync/inventory/checkpoint/tests/verify.py
```

The gate passed on PostgreSQL 17.11 with Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088`. A fresh-process Jobs runner sealed
50,000 paths across 250 coverage pages and 253 continuation receipts.
The fixture recovered the first lease after rollback, retried a rolled-back
coverage write, and replayed a committed step after a simulated lost settlement.
It checked wake notifications, crossed cursors, forged claims, cancellation,
supersession, and exact replay. The persisted inventory, checkpoints, Jobs,
and receipts contained neither the fixture's source bytes nor its private URL.
