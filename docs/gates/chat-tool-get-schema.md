# Chat schema tool gate

`GetSchema.run_get_schema(pool, scope, invocation)` accepts the decoded `ChatToolCall` and authenticated `ChatToolScope`. It calls `authorize_chat_tool_read` and reads the catalog in one read-only, repeatable-read PostgreSQL transaction. This entry point includes cached seven-day event counts and live-field null rates. The scoped cache reader requires the current field-stat source revision and deletion epoch, with a cache cutoff at or before the turn cutoff. Missing statistics use JSON `null`. [Entrypoint](../../services/api/chat/tools/get_schema/get_schema.mpl) · [Migration](../../db/migrations/postgres/20261127090600_chat_schema_stats.up.sql)

Results carry stable IDs, logical view names, and entities linked to the returned live fields. A view name can be `null` when the logical naming rules cannot produce a unique alias. Text search checks event names, logical aliases, live fields, and linked entities. An unknown ID can suggest names for a one-character edit or adjacent transposition. A miss falls back to up to ten events by cached volume. An empty catalog returns `match: "empty"`.

Each response contains up to 20 events and 40 fields per event. The complete JSON is capped at 2,500 UTF-8 bytes as a conservative token bound. Event summaries get space before fields. The `field_columns` array labels the field rows, and `truncated` marks clipped text or omitted rows. The tool returns `invalid_schema_call`, `chat_scope_denied`, or `schema_unavailable` on failure.

## Evidence for checked answers

Chat dispatch uses `run_get_schema_for_answer` and passes the registry and deletion epochs of the claimed result turn. The dispatch checks the stored turn, including its exact cutoff, before and after the tool call. The schema read compares the project’s registry and deletion epochs in the same snapshot that provides the catalog. Publication checks and locks both epochs again. The catalog is evidence of the schema observed in that turn. Durable replay applies current access, the deletion epoch, and the normal frame expiry. Registry edits after publication can leave historical schema wording visible until the frame expires. [Dispatch](../../services/api/chat/dispatch.mpl) · [Turn projection](chat-turn-projection.md)

The field-stats reader provides cache validity as of the read. It has no deadline for the underlying contributing rows. The guarded model response omits `volume_7d` and `null_rate` and ignores cached volume in match ordering and truncation. It orders by match score and then stable event ID. A miss returns up to ten events in ID order with `match` set to `catalog`. The response preserves catalog IDs, names, types, semantic labels, units, descriptions, view names and linked entities under the catalog authority above. Dispatch classifies that projection as `NoTransientSource` and passes it through the model boundary and redaction guard. Other tools’ contributing source deadlines continue to bound shared prose.

## Verification

Pass on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and the cached PostgreSQL 18.7 image. The fixture ran as `bind_api` under a separate migration owner. It checked two tenants with overlapping stable IDs, denied scopes, a retired field and its replacement, present and missing statistics, stale cache revision and cutoff, deletion epoch changes, logical name collisions, fallback order, an empty catalog, and all three output limits. It also checked that cached values and physical slots stay out of the schema response. The fixture removed its temporary package and database. [Schema fixture](../../services/api/chat/tools/get_schema/fixture/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/get_schema/fixture/verify.py
```
