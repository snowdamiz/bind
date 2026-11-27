# Chat turn projection

`Chat.TurnProjection.project_chat_turn_answer(conn, turn, output, offers)`
returns the adopted `ChatFrameAnswer`. Pass the `ResultTurn` for the claimed
ask, the output of `run_chat_turn`, and the offers returned by
`stage_turn_actions` for that same turn. Authenticate the session in the
publication transaction and use the same connection to project and call
`commit_chat_frame_answer`. After an ambiguous commit, retry with the exact
projected answer and attempt ID. Deliver the result through authenticated
frame replay. [Mesh interface](../../services/api/chat/turn_projection.mpl) ·
[Frame store contract](chat-frames.md)

The projection verifies each reference against its committed turn and call
slot. It emits one `FrameResult` per query, `FrameItem` per preview, and
`FrameAction` per live staged offer, in tool call order. It follows the
references with the rendered text of checked sentences. Internal bindings,
tool arguments, rows, and private drafts stay with the turn and its scoped
stores. A completed turn yields `FrameComplete`. Other turn outcomes yield
`FrameFailed`. Cancellation and claim expiry belong to the caller and the
frame store.

The publication deadline is the earliest of the checked source deadlines
and the storage deadlines of the referenced payloads and offers. For prose,
the projection considers all tool data in the sealed request that produced
checked sentences, including facts without a cell citation. An unknown or
expired contributing source produces a terminal-only `FrameFailed`. The
same outcome applies when the text exceeds 128 sentences or 16 KiB, or the
credential scanner detects a token. The frame store applies its own 24-hour
limit and deletion epoch fence at publication and replay.

The guarded `get_schema` response contributes catalog evidence from the
turn's registry and deletion epochs. It omits cached aggregates and uses
catalog order for unmatched searches. The source deadline for any other
tool in the same sealed request still applies. [Schema evidence](chat-tool-get-schema.md)

The dispatcher's `source_expiry` callback must provide a conservative absolute
Unix deadline in nanoseconds for the executed read bound. Each query in a
preview needs coverage. A static preview has only its stored payload deadline.
A result payload capped at 24 hours cannot establish source coverage.
Replaying a query can recheck its stored executed lower bound. A stored
deadline strictly below the cap also establishes a conservative source
deadline for query or preview replay. A query-backed preview with only the
cap has unknown source coverage on replay.

## Verification

The native turn fixture uses PostgreSQL 17.11, ClickHouse 26.3.72.6, the Bind
Mesh pin, and a loopback provider. It verifies the scoped result, preview, and
action through publication and replay. Prose based on `search_logs` rows or
a nonzero candidate count inherits the earliest contributing TTL. Replay
masks the text once the deadline passes. A zero-candidate result completes
without a source deadline. The fixture also checks source coverage without
an explicit citation, a live payload with an expired source, an expired
payload with retained query evidence, the text limits, credential rejection,
and epoch invalidation at the original cursors.
The schema cases check durable replay with populated and missing caches,
the query deadline in a mixed answer, registry changes during the provider
call, and deletion epoch invalidation of schema prose.
[Native fixture](../../services/api/chat/turn/fixture/verify.py)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/turn/fixture/verify.py
```
