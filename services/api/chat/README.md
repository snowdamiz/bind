# Durable chat threads

Chat uses `/v1/ws/chat/<project_id>` on a private Mesh WebSocket listener. The handshake requires the configured app Origin and a valid `__Host-bind_session` cookie. The API checks project access and the live deletion journal at upgrade and for each valid command. Threads belong to the authenticated user within that project. The PostgreSQL stores enforce project and user scope.

## Protocol

Every client command is a JSON object in a text message of at most 65,536 bytes. All commands require `kind`, a positive JavaScript-safe integer `seq`, and `thread_id`. IDs use lowercase canonical UUID strings. The decoder rejects unknown kinds, extra fields, and duplicate keys.

| Kind | Additional fields | Behavior |
| --- | --- | --- |
| `ask` | `request_id`, `text` | Use a null `thread_id` to create a thread. Use an existing ID to append. Text must be nonblank, free of NUL, and at most 6,000 UTF-8 bytes. |
| `resume` | `after_seq` | Replay up to 32 frames after this sequence. Use 0 to reload from the beginning. |
| `confirm` | `action_id` | Applies a pending change through the scoped confirmation adapter and returns its receipt. |
| `cancel` | `turn_id` | Returns `no_active_turn` for a visible thread. |

An ask commits the thread and question before the server sends a `status` frame with `status: "stored"` and the question text, followed by a `done` frame with `outcome: "stored"`. Both carry `thread_id`, `request_id`, and the original thread-local sequence. The same request ID and text return the same message on retry. A different text for the same request ID returns `request_conflict`. When the first reply is lost, retry with the original request ID and a null thread ID.

Each replay returns stored thread frames and ends with a `status: "replayed"` control frame. Use its `next_seq` as the next cursor while `has_more` is true. `head_seq` is the highest sequence observed when the server took that page. Keep the thread ID and last contiguous sequence across reconnects. If the client clears its rendered history on reload, start at sequence 0. An ask from another connection can leave a gap. Resume from the last contiguous sequence to fill it.

Server frames echo the current command sequence in `reply_to`. Errors and replay controls use `seq: 0` and do not advance the replay cursor. Parse failures use `reply_to: 0`. An absent or out-of-scope thread returns `thread_not_found`. Revoked membership or session access, a project tombstone, or a pending deletion decision closes the socket with code 1008 on a valid command.

`Chat.Route.load_chat_context` returns the most recent contiguous suffix of up to 24 messages and 6,000 UTF-8 bytes in chronological order. The byte limit is a conservative proxy for the recent-turn token budget. The thread accepts up to 600,000 bytes of question text. The listener defaults to receipt-only asks and always replays committed answers using the durable frame sequence. The native model turn is a separate server opt-in. [Frame store](../../../docs/gates/chat-frames.md) · [Execution configuration](../../../docs/gates/chat-listener-execution.md)

## Server registration

After applying the migration, set `BIND_CHAT_WS_PORT` on the authenticated API. Choose a private listener port distinct from `HTTP_PORT`, `BIND_INSTALL_WS_PORT`, and `BIND_LOGS_WS_PORT`. Empty configuration leaves chat off. The production Envoy routing still needs a path-specific upgrade route to each API instance's chat port.

The listener requires Bind's existing strict Mesh adapter on pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. It binds loopback and rejects binary input and duplicate Origin or Cookie headers. Startup probes for the adapter and refuses to enable chat with the stock Mesh runtime. See the [strict adapter build instructions](../tests/logs-live.md#run-the-gate).

## Native proof

Run from the Bind root with an installed compiler from the Mesh pin, the strict runtime archive, PostgreSQL 17 binaries, and Python with `websockets`.

```sh
MESHC=/path/to/pinned/meshc \
  MESH_RT_LIB_PATH=/path/to/strict/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/tests/verify.py
```

The proof passed on macOS arm64 with PostgreSQL 17.11, Mesh 0.1.8 from the Bind pin, and `websockets` 16.0. It runs the up, down, and up migrations and uses the same PostgreSQL data after restarting the assembled API. It checks exact 64 KiB admission, binary rejection, reconnect replay, append retries, concurrent sequencing, tenant and user isolation, deletion and membership revocation, and history bounds. It replays a seeded answer and its expired position, then appends a receipt-only ask on the same sequence. The stock archive control passed as well. Set `BIND_STOCK_MESH_RT` to replay it. The runner stops the Mesh and PostgreSQL processes and removes its temporary build and database directory. Browser and deployed proxy behavior remain unverified.
