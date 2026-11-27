# Chat action review and confirmation

`GET /v1/projects/:project_id/chat/threads/:thread/actions/:action` uses the
app session cookie and the exact project, thread, user, and action scope.
The project ID uses canonical decimal and both UUIDs use lowercase canonical
form. Any supplied Origin must match the configured app origin. Responses
include `Cache-Control: no-store` and `Vary: Origin`.

- A pending offer has `action_id`, `status: "pending"`, `kind`, `target_id`,
  and `title`. The title is at most 160 Unicode characters and falls back to
  the action label if the draft has no usable title. An update also has
  `changed_fields`, an array from `title`, `description`, `query`, `config`,
  `link`, and `layout` in that order. PostgreSQL compares the proposed item
  with the corresponding item at the exact dashboard head. The summary
  contains field names only. Alert readings and backtests are outside this
  projection.
- An applied action has `action_id`, `status: "applied"`, `kind`,
  `target_id`, and `version` as a canonical decimal string. The browser can
  recover this receipt when the dashboard head has moved past that version.
  The GET still requires current membership, the original registry and
  deletion epochs, and an unexpired action.
- An inaccessible, missing, stale, rejected, or expired action returns
  `404 chat_action_not_found`. Missing or invalid sessions return
  `401 unauthenticated`, mismatched origins return `403 origin_mismatch`,
  and read failures return `503 chat_action_unavailable`.

Both successful statuses use one of `save_item`, `update_item`, or
`create_alert` as `kind`. The review response excludes draft contents,
snapshots, sample rows, compiled SQL, and model metadata.
[HTTP route](../../services/api/chat/action_route.mpl)

## WebSocket command

Send `{"kind":"confirm","seq":17,"thread_id":"<uuid>","action_id":"<uuid>"}`
on the strict app WebSocket. The server resolves the session and thread on
each command. The authorization transaction ends before the confirmation
adapter runs. The adapter uses the API's configured dashboard query executor
and the store commits the business write and receipt together.

```json
{"kind":"action","status":"applied","seq":0,"reply_to":17,"thread_id":"<uuid>","action_id":"<uuid>","action_kind":"save_item","target_id":"itm_NewLogs","version":"2"}
```

The reply is outside the durable frame sequence. Repeating `confirm` with
the same IDs and a new command sequence returns the stored outcome and echoes
the new `reply_to`. The store's applied-receipt replay policy allows this
retry after the review window closes if the editor, project, and ask still
qualify. Use the GET route to recover applied state during the review window.
[WebSocket route](../../services/api/chat/route.mpl) ·
[Pending-action store](chat-pending-actions.md)

Errors use `{"kind":"error","seq":0,"reply_to":17,"code":"…"}`.
`thread_not_found` covers an unavailable thread. `no_pending_action` covers
an inaccessible, missing, rejected, or expired pending action.
`action_authority_changed`, `action_base_changed`, and
`action_channel_changed` cover changes since staging.
`action_validation_failed` and `action_validation_unavailable` cover
validation failures. `storage_unavailable` covers other failures.
The strict listener closes with code 1008 when per-command project or session
authorization fails.

## Native verification

The fixture passed on macOS arm64 with Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088` and Bind's strict WebSocket
adapter, PostgreSQL 17.11, ClickHouse 26.3.72.6, and Python `websockets` 16.0.
It starts the assembled API and stages actions through the native store.

- It checks bounded pending and applied responses, includes controls for the
  same thread UUID under a different user and project, and verifies that
  unauthorized commands run no ClickHouse reads or business writes.
- It confirms all three action kinds. The dashboard log query runs as
  `bind_dash` with the scoped project. Concurrent commands and a reconnect
  return the same save receipt with one changelog entry and no replay entry.
- It covers an advanced dashboard head, an invalid update, action expiry,
  session revocation, changed registry and deletion epochs, and a project
  tombstone.

The fixture stages offers directly. Browser interaction, model-driven offer
projection, and deployed ingress are outside this gate.
[Native fixture](../../services/api/chat/tests/verify_confirmation_wire.py) ·
[Strict runtime setup](../../services/api/tests/logs-live.md#run-the-gate)

The existing WebSocket, ask-admission, pending-store, and confirmation adapter
fixtures also passed. The WebSocket fixture included the stock runtime startup
control. The runners removed their temporary binaries, PostgreSQL data, and
ClickHouse containers and volumes.

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/strict/libmesh_rt.a
export PG_BINDIR=/path/to/postgresql-17/bin
python3 -B services/api/chat/tests/verify_confirmation_wire.py
python3 -B services/api/chat/tests/verify.py
python3 -B services/api/chat/tests/verify_admission.py
python3 -B services/api/chat/actions/fixture/verify.py
python3 -B services/api/chat/confirmation/fixture/verify.py
```
