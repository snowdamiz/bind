# Native chat turn execution

The route calls `Chat.TurnExecution.execute_chat_turn` after it commits the
stored ask. Pass the API pool, its server-owned database URL, the signed-in
session token, the scoped `ResultThread`, the stored request ID, a
`Fun(ResultTurn) -> ChatTurnConfig!String` factory, and `ChatTurnOptions`.
The factory receives the claimed result authority for routing and settings.
[Execution module](../../services/api/chat/turn_execution.mpl)

The bridge starts guarded execution only after PostgreSQL acknowledges the
one-time claim commit. It verifies the result turn against the claim's
deletion epoch and checks the session again before execution. The provider
runs outside the claim transaction. Execution uses the earliest of the
standard 90-second budget, the caller's absolute monotonic deadline, and a
conservative bound of 120 seconds after ask creation.

The bridge stages drafts through the session-gated action adapter. It then
authenticates, projects, and publishes on one short-lived connection in one
transaction. An unacknowledged publication commit gets one retry in a fresh
authenticated pooled transaction with the identical answer, attempt ID, and
epoch. A lost claim acknowledgement grants no execution and the store closes
the claim on expiry. The session token stays in execution memory.
[Frame store](chat-frames.md) · [Turn projection](chat-turn-projection.md)

| Result | Caller behavior |
| --- | --- |
| `TurnPublished(receipt)` or `TurnFailed(receipt, reason)` | Use authenticated frame replay to deliver the inclusive receipt range. The failed result's reason is for the caller. Durable frames carry the terminal outcome. |
| `TurnInFlight` | An earlier invocation holds the claim. Continue normal replay. |
| `TurnClosed` | The store grants no claim. Replay can return an existing answer or the terminal frame recorded when the store closed the claim. Receipt-only asks still replay their stored pair. |
| `Err("access_revoked")` | Apply the route's access-revocation behavior. |
| `Err("storage_unavailable")` | The operation could not establish its result. Authorized replay resolves any committed frames. |

A current authorized claim can publish a single failure frame when the
deadline elapses, the config or guard refuses execution, or a required result
read fails. PostgreSQL closes stale claims under its existing deadline and
deletion-epoch checks.

## Verification

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/turn_execution/fixture/verify.py
```

The gate uses Bind's Mesh pin `61f423a8`, PostgreSQL 17.11, ClickHouse
26.3.72.6, and a synthetic loopback provider. Two native invocations overlap
while the first provider request is held. Only the winning turn bills two
model calls, reads the scoped ClickHouse result, and publishes the staged
action and checked text. The remaining cases cover tenant denial, session
revocation, deletion epoch changes, deadlines, guard and config refusal,
missing result payloads, and legacy receipts.

The fixture drops the PostgreSQL claim commit acknowledgement and verifies
zero provider connections through a duplicate invocation and expiry. A
separate fault drops the publication commit acknowledgement and removes the
backing result payload. The bridge returns the original range with one
durable frame batch. The gate stops its loopback services and PostgreSQL and
removes its temporary build, ClickHouse container, volume, and network.
[Native fixture](../../services/api/chat/turn_execution/fixture/verify.py)
