# Chat tool dispatch and result publication

`Chat.Dispatch.dispatch_chat_tool` takes the authenticated `ResultTurn`, the turn’s remaining budget, the tool name and its original JSON arguments. It checks the closed argument contract and rechecks the turn’s membership, registry epoch, and deletion epoch before and after execution. The turn owner passes the returned balance to the next invocation. [Dispatcher](../../services/api/chat/dispatch.mpl)

The budget admits up to eight model calls, ten tool calls, six data reads, and three repairs within 90 seconds. Each read reserves its full scan ceiling. Successful reads return unused scan capacity. Invalid Query IR or logical SQL uses a repair and leaves the data-read allowance available. Two query validation failures select the strong tier. Log search charges the page read and, for an empty page, a second read for the scoped candidate count. Dashboard validation during save and update uses the same turn balance with the dedicated dashboard reader.

The dispatcher commits `run_query` and `preview_item` evidence in the result ledger before returning their IDs. A replay of a published call reads the committed projection and uses no ClickHouse request. The ledger retains exact rows and bounds. The server supplies any earlier source-expiry deadline through the dispatch configuration. SQL and web row evidence stay out of `model_json`. That string still needs the model guard before it enters a prompt. Save, update, and alert tools return private drafts for the confirmation coordinator. [Result ledger](chat-result-store.md) · [Argument contract](chat-tool-contract.md)

The dispatch interface processes one call at a time. The WebSocket turn owner still needs to connect the model transport, guarded answers, result frames, and confirmation. The alert preview adapter must supply authoritative bounded readers before the tool can report current or historical values.

## Verification

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/tests/verify_dispatch.py
```

The native consumer imported the assembled API package on the Bind Mesh pin `61f423a8`, PostgreSQL 17.11, and ClickHouse 26.3.72.6. It verified an exact query window and result, durable replay with no engine read, changed-argument conflicts, stored note and chart previews, and confirmation-only save and update. The chart save used `bind_dash` and stopped before ClickHouse when the turn had spent all six reads. A deletion committed during execution withheld both web and model evidence. The fixture also exercised search accounting, model and tool caps, repair escalation, the deadline, and tenant denial. It stopped the disposable database and engine and removed its build. [Native fixture](../../services/api/chat/tests/verify_dispatch.py)
