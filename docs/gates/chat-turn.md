# Native chat turn

`Chat.Turn.run_chat_turn` loads the stored ask and bounded earlier developer messages through the authenticated `ResultTurn`. The caller supplies the project consent, fast and strong routes, per-call spend reservations, and the metering pool. Each provider call uses the remaining turn budget and the same absolute monotonic deadline. The turn uses the thread ID for routing and a new random boundary for its tool data. [Turn module](../../services/api/chat/turn.mpl)

The loop passes the original JSON arguments to the dispatcher. The transport generates correlation IDs within the provider request and seals every request with Guard. Prose can cite only committed query cells present in the sealed request. The checker substitutes redacted text and exact number tokens, retains checked sentences through repair, and returns a fixed line when the repair or model budget runs out. The result includes committed result IDs and private confirmation drafts. [Evidence binding](../../services/api/chat/turn/evidence.mpl)

The run-query projection reads the ClickHouse response with the lossless JSON parser. Both the ledger and the model receive the original numeric tokens. [Query projection](../../services/api/chat/tools/run_query/.package/query_projection.mpl)

Provider replies and checked sentences are buffered. Tool batches run serially against the shared turn budget. The caller owns WebSocket framing, cancellation, answer persistence, confirmation, and summary compaction. Context assembly covers recent stored questions and current-turn tool data. Catalog and item context, prior-turn result citations, and bare logical SQL literal allowances are outside this implementation.

The transport computes the HTTP timeout from the absolute deadline after metering admission. The pinned HTTP runtime accepts relative millisecond timeouts. The turn rejects any completion that returns after the absolute deadline. [Transport](../../lib/llm/transport/llm_transport.mpl)

## Verify the turn

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/turn/fixture/verify.py
```

The fixture builds a disposable source copy with the provider endpoint set to loopback. It uses the Bind Mesh pin `61f423a8`, native PostgreSQL 17.11, and cached ClickHouse 26.3.72.6. It checks scoped execution, ledger commit before the next model call, exact UInt64 and Decimal substitution, denied citation of a truncated row, sentence repair, and budget exhaustion. It also checks tier routing, private drafts, the hostile data canary, authority changes during a read, and zero provider connections when admission fails. [Fixture](../../services/api/chat/turn/fixture/verify.py)

The turn fixture stages an update and recovers the same action ID on replay. An unrecognized session receives `action_scope_denied`. [Pending action contract](chat-pending-actions.md)
