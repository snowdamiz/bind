# Chat pending actions

The §9 T7.2 and T7.4 store persists drafts for `save_item`, `update_item`, and
`create_alert`. PostgreSQL assigns an action UUID to each project, user, thread,
turn, and tool call index. The turn must exist in the result ledger and belong
to a stored ask. An exact retry returns the UUID from that slot. Changing the
kind, target, base revision, or encoded draft produces `action_call_conflict`.
[Mesh package](../../services/api/chat/actions/mesh.toml) ·
[PostgreSQL migration](../../db/migrations/postgres/20261127095730_chat_pending_actions.up.sql)

## Store and confirm a draft

The caller supplies the current session token and constructs the scope from
authenticated state. All action operations verify the session, editor role,
owned ask, and current project authority in PostgreSQL. The stored turn binds
the registry epoch, deletion epoch, and cutoff. Reading or confirming a
pending draft requires the original epochs and dashboard base. The alert publisher requires an absent
rule head and locks the eligibility rows for every selected channel.

`Chat.TurnActions.stage_turn_actions` takes the checked artifacts from the
guarded turn. It checks their stored ask, scope, epochs, and call indexes.
The actions commit together, in call-index order. An exact retry returns the
same action IDs. A conflict on any slot rolls back the batch. The returned
action IDs, kinds, and target IDs identify offers for
the browser. The private drafts stay in the store.

1. Open the result turn before running the tool. Pass the checked tool draft's
   scope and epochs as a `ResultTurn` to `stage_action`. Use the dispatcher's
   zero-based call index.
2. Use `read_action` with the action UUID and exact turn scope. It returns a
   typed pending draft, an applied receipt, or a rejected or expired status.
3. Use `prepare_action` to run the trusted adapter against the stored draft.
   Rebuild the intended change and perform the expensive validation here.
   The adapter returns a typed publication with the action's expected stamp.
4. Pass the prepared publication to `confirm_action`. The transaction locks
   the current authority and the action row, checks the expected stamp, and
   writes the business effect and receipt together. Dashboard publication
   uses `dashboard_publish_revision` with its expected head. A lost response
   can be recovered by reading the action or retrying the same confirmation.

| Tool draft | Input to stage | Prepared publication |
| --- | --- | --- |
| `SaveItemDraft` | Use `SaveItem(expected_head, item_id, snapshot)` and `replay.call_index`. | Validate the resulting dashboard under §7 and pass the full snapshot with its changelog changes. |
| `UpdateItemDraft` | Use `UpdateItem(expected_head, item_id, replacement_json)`. Encode the replacement and use the dispatcher's call index. | Apply the replacement to the expected revision, validate the intended edit, and pass the full snapshot with its changelog changes. |
| `PendingChatAlert` | Use `CreateAlert(rule_id, policy)` and `call_index`. The rule ID comes from the canonical policy. | Pass the alert validation document. The store publishes the stored policy with its explicit channels. |

Private drafts have a 1 MiB UTF-8 limit. Dashboard item validation fields,
including executed SQL and sample rows, are removed before storage. The alert
draft contains the canonical policy. Current readings and backtest evidence
belong to the tool's preview, outside this store. The caller supplies checked
ItemSpecs and alert policies with sensitive literals handled by the existing
input and redaction boundaries. The HTTP review route checks the browser
origin and reads a bounded projection from the store.
[Confirmation wire](chat-confirmation-wire.md)

`reject_action` clears the pending draft and leaves a durable rejected status.
Drafts expire after 24 hours. Schedule `purge_expired_actions` as `bind_worker`
to clear expired drafts in batches of up to 1,000. Rejected, expired, and
applied actions retain the slot and UUID until the parent turn is removed.
An applied receipt can be replayed by a current editor even after the head or
epochs advance while the project remains active.

`confirm_thread_action` supports the WebSocket command, which supplies an
action UUID without a turn ID. Pass the authenticated `ResultThread` and a
trusted `PendingAction -> ActionPublication` validator. The store resolves
the action to its original ask within that thread, reads the authorized
draft, and releases the database connection before calling the validator.
It then rechecks authority and the revision head when it commits the effect.
The store receipt includes the original turn ID. An applied action
returns its existing receipt without calling the validator again.

## Verification

The native fixture passed on PostgreSQL 17.11 with Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088`. It applied the migration as a
non-superuser without `BYPASSRLS` and ran the repository as `bind_api`.
[Native fixture](../../services/api/chat/actions/fixture/verify.py)

- Exact staging retries, scoped call slots, and denied access across project,
  user, thread, and ask boundaries.
- Concurrent staging of the same batch in different orders returned the same
  IDs. A conflict after the first insert rolled back that insert.
- Confirmation by action UUID resolved the original ask, reused a connection
  during validation, and returned the same receipt on retry. A validator
  denial left the action pending and the dashboard unchanged.
- Real dashboard revision and alert rule writes. A deferred receipt failure
  rolled back both the revision and the changelog. Concurrent confirmations
  and a retry after a discarded acknowledgement returned the same receipt.
- A confirmation raced a rejection and a competing dashboard publication.
  Held session, membership, registry, channel, and ask changes fenced
  publication. A deletion epoch change invalidated an outstanding draft.
- Expired and rejected drafts were cleared. The down migration left the stored
  asks intact.

The result store fixture also passed. All 70 PostgreSQL migrations applied
in repository order as `bind_migrator`. An API build in a disposable checkout
compiled adapters for all three existing tool draft types with this package.

The fixture supplies approved dashboard snapshots and an alert validation
document. The confirmation wire fixture exercises the registered command and
its live dashboard and alert validation.
[Confirmation wire](chat-confirmation-wire.md)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
	PG_BINDIR=/path/to/postgresql-17/bin \
	python3 -B services/api/chat/actions/fixture/verify.py
```
