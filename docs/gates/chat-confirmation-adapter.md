# Chat confirmation adapter

`Chat.Confirmation.Adapter.prepare_chat_confirmation(pool, dashboard_executor, pending)`
takes the `PendingAction` from `read_action` and calls the store's
`prepare_action`. It checks the stored registry and deletion epochs before
validation. Dashboard actions also read the exact project head in the same
read-only transaction. The live queries run after that transaction ends.
[Adapter](../../services/api/chat/confirmation/adapter.mpl)

- `save_item` replays the existing placement helper against the current
  dashboard and checks that the result matches the stored proposal. The
  changelog records the added item and the affected page.
- `update_item` reapplies the tool's editable fields to the exact head item.
  It preserves the item's identity, origin, pin, and provenance, and appends
  the edited paths to `user_modified`. The changelog records the changed item.
- Both dashboard actions run the shared §7 save validator at confirmation
  time. The validator regenerates query evidence and applies the page refresh
  budget.
- `create_alert` checks the canonical user-owned, chat-created policy and
  calls the alert save execution validator. A rollup fails when record
  exclusions cannot be applied. The pending store checks and locks the
  original explicit channel selection during publication.

The WebSocket caller uses `confirm_chat_action(pool, session_token, thread,
action_id, dashboard_executor)`. Pass the authenticated thread and the action
ID from the developer's confirm command. The store resolves the original ask,
runs the adapter, and rechecks the stamp and current authority before it
writes the effect and receipt together. The store receipt includes the
original ask. The WebSocket route calls the adapter after its session and
Origin checks and returns a correlated reply.
[Pending action contract](chat-pending-actions.md) ·
[Confirmation wire](chat-confirmation-wire.md)

## Verification

The native fixture passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`,
PostgreSQL 17.11, and ClickHouse 26.3.72.6. It used the `bind_api` and
`bind_dash` roles, the repository migrations, and synthetic data.
[Native fixture](../../services/api/chat/confirmation/fixture/verify.py)

- The store returned item-save, item-update, and measured alert-create
  receipts. Dashboard changelog entries used the action UUID. A repeated
  confirmation replayed the original receipt.
- A wrong-project action and a revision number that existed only in another
  project failed. Saved query evidence contained the visible row and excluded
  the deleted and foreign rows.
- A forged pin change, non-chat alert policy, stale deletion epoch, missing
  reader, rollup without record exclusion coverage, and failed ClickHouse
  execution left the action pending and wrote no revision, changelog, or rule.
- A competing dashboard revision committed during the ClickHouse read.
  Confirmation rejected the stale head, and a new action against the new head
  saved the item and page.

The existing save-item, update-item, and pending-store fixtures passed. The
confirmation fixture builds against the assembled API and applies all three
actions through the thread and action-ID entry point.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
	PG_BINDIR=/path/to/postgresql-17/bin \
	python3 -B services/api/chat/confirmation/fixture/verify.py
```
