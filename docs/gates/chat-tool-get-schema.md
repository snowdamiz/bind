# Chat schema tool gate

`GetSchema.run_get_schema(pool, scope, invocation)` accepts the decoded `ChatToolCall` and authenticated `ChatToolScope`. It calls `authorize_chat_tool_read` and reads the catalog in one read-only, repeatable-read PostgreSQL transaction. The timestamped migration gives `bind_api` a scoped reader for cached seven-day event counts and live-field null rates. A cache entry must match the source revision and deletion epoch and end at or before the turn cutoff. Missing statistics use JSON `null`. [Entrypoint](../../services/api/chat/tools/get_schema/get_schema.mpl) · [Migration](../../db/migrations/postgres/20261127090600_chat_schema_stats.up.sql)

Results carry stable IDs, logical view names, and entities linked to the returned live fields. A view name can be `null` when the logical naming rules cannot produce a unique alias. Text search checks event names, logical aliases, live fields, and linked entities. An unknown ID can suggest names for a one-character edit or adjacent transposition. A miss falls back to up to ten events by cached volume. An empty catalog returns `match: "empty"`.

Each response contains up to 20 events and 40 fields per event. The complete JSON is capped at 2,500 UTF-8 bytes as a conservative token bound. Event summaries get space before fields. The `field_columns` array labels the field rows, and `truncated` marks clipped text or omitted rows. The output contains catalog metadata and aggregates. The caller wraps it in the per-turn data boundary and applies the model redaction guard before use. The tool returns `invalid_schema_call`, `chat_scope_denied`, or `schema_unavailable` on failure.

## Verification

Pass on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and the cached PostgreSQL 18.7 image. The fixture ran as `bind_api` under a separate migration owner. It checked two tenants with overlapping stable IDs, denied scopes, a retired field and its replacement, absent and stale statistics, deletion epoch changes, logical name collisions, fallback order, an empty catalog, and all three output limits. It also checked that stored values and physical slots stay out of the model JSON. The fixture removed its temporary package and database. [Live fixture](../../services/api/chat/tools/get_schema/fixture/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/get_schema/fixture/verify.py
```
