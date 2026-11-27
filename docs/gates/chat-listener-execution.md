# Native chat listener execution

The strict chat listener stays receipt-only unless `BIND_CHAT_EXECUTION=1`.
An opted-in listener reserves capacity for the ask before it writes, then queues
the turn after PostgreSQL commits the question and its two receipt frames.
Four workers share a limit of 28 accepted asks, including work that is running.
When capacity is full, a valid ask receives `turn_busy` before any write. The
caller can retry with the same request ID. Each turn uses the existing one-time
PostgreSQL claim and an absolute 90-second deadline that includes queue time.
[Listener](../../services/api/chat/route.mpl) · [Execution bridge](chat-turn-execution.md)

The listener reads each committed answer page under the current session and
thread authority. The frames use the original ask command's `reply_to` and the
durable thread sequences. Receipt, answer and confirmation responses have the
same wire shape in either mode. A duplicate ask preserves its original receipt
sequences and can recover a nearby closed answer under the new command sequence.
A reconnect uses `resume` from the last contiguous sequence. If the first replay
ends before publication, repeat `resume` to read the result once it commits.
A duplicate of a still-running ask returns its stored receipts and relies on
replay for the result. A retry can recover an unclaimed ask within the store's
120-second window. An abandoned **claimed** attempt is closed by the first
replay after expiry. [Frame store](chat-frames.md)

The listener returns `no_active_turn` for an authorized `cancel` command. The
store accepts an answer only from the fenced attempt holder. This integration
has no atomic cancellation transition for a separate WebSocket command, or
cancellation signal through provider, tool and draft staging. The claim holder
may still finish and publish after the command.

## Server configuration

Enable the strict chat port and apply the chat frame, action, result, log
retention, LLM metering, and project model-processing migrations first. The
listener reads the project's current processing setting under the claimed turn
authority. The metering reservation checks it again before provider dispatch.
The PostgreSQL metering limits must allow the chat lane, purpose and project.

| Setting | Required value |
| --- | --- |
| `BIND_CHAT_WS_PORT` | A private port on the authenticated API. |
| `BIND_CHAT_EXECUTION` | `1` to enable. Empty or `0` keeps receipt-only behavior. |
| Dashboard reader | The existing dashboard ClickHouse endpoint and `bind_dash` secret. |
| `BIND_CHAT_CLICKHOUSE_PASSWORD_FILE` | Dedicated `bind_chat` password. The default is `$CREDENTIALS_DIRECTORY/clickhouse_chat_password`. |
| `BIND_CHAT_LONG_CLICKHOUSE_PASSWORD_FILE` | Optional `bind_chat_long` password. |
| `BIND_CHAT_METER_DATABASE_URL_FILE` | Separate PostgreSQL login to the same database with EXECUTE on `llm_reserve` and `llm_finalize`. The default is `$CREDENTIALS_DIRECTORY/chat_meter_database_url`. The browser API login is kept separate. |
| `$CREDENTIALS_DIRECTORY/openrouter_api_key` | Server-owned credential for the fixed US OpenRouter endpoint. |
| `BIND_CHAT_FAST_MODEL`, `BIND_CHAT_STRONG_MODEL` | Exact model IDs accepted by the transport for each tier. |
| `BIND_CHAT_FAST_ENDPOINTS`, `BIND_CHAT_STRONG_ENDPOINTS` | Comma-separated endpoint slugs qualified by the operator for US routing and zero retention. |
| `BIND_CHAT_FAST_RESERVED_NUSD`, `BIND_CHAT_STRONG_RESERVED_NUSD` | Positive, operator-priced upper bounds per call in nano-USD. |

The transport requests zero retention, denies data collection and disables
provider fallback. The API needs provisioned role-specific ClickHouse
credentials, a metering login on the same database instance, vetted endpoint
lists and verified prices. An explicit opt-in with missing files, invalid
routes, or inadequate metering privileges fails startup.
[Server configuration](../../services/api/chat/config.mpl)

Live log search uses the scoped stored-row and published-policy expiry. Query
results and query-backed previews require source-lifetime evidence that the
current query callbacks lack. Startup leaves those payload publications
unavailable. Static previews and action confirmation can use the existing
stores. The listener supplies no production alert history reader.
[Log source lease](chat-tool-search-logs.md) · [Turn projection](chat-turn-projection.md)

## Exercise the native path

Run the fixture with the Bind Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`,
its strict WebSocket runtime, PostgreSQL 17.11, the cached ClickHouse 26.3.72.6
image, and Python `websockets`. The fixture runs the assembled API from a
temporary source copy with the provider URL changed to loopback.

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/strict/libmesh_rt.a
export PG_BINDIR=/path/to/postgresql-17/bin
python3 -B services/api/chat/tests/verify_listener_execution.py
python3 -B services/api/chat/tests/verify.py
python3 -B services/api/chat/tests/verify_confirmation_wire.py
```

Set `BIND_STOCK_MESH_RT` to include the stock-runtime startup control in the
WebSocket regression.

## Local result

All three gates passed on macOS arm64 using the pinned Mesh compiler,
PostgreSQL 17.11, ClickHouse 26.3.72.6, and Python `websockets` 16.0. The
strict listener rejected partial route and same-login metering configuration.
A held synthetic model request showed a committed ask and claim with only the
two receipt frames visible. The socket continued to accept commands during
the call. The turn published a scoped preview result, an action, checked
text, and a terminal reply. Its stored expiry matched the scoped log policy's
deadline. Reconnect and duplicate asks returned the committed sequences with
their own reply correlation. The provider and PostgreSQL meter recorded two
calls total for the completed turn. The opt-out turn committed one failed
terminal frame with zero provider connections and zero additional tool reads.
The existing WebSocket regression also ran its stock-runtime startup control,
and the confirmation regression applied all three action kinds.
