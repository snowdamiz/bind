# T7.2 search_logs

`SearchLogs.search_logs(pool, config, scope, invocation)` takes a checked `ChatToolCall` and an authenticated `ChatToolScope`. Pass the `bind_chat` ClickHouse reader to `live_search_logs_config`. Its PostgreSQL statement returns the authorized project's retention from the loader's latest published policy. The tool reads policy and deletion exclusions in the transaction that authorizes the thread, then rechecks membership, policy and deletion epoch before returning either payload. [Tool package](../../services/api/chat/tools/search_logs/search_logs.mpl)

The default covers the 24 hours before the turn cutoff. Explicit windows must fit inside project retention and end at or before the cutoff. The canonical logs compiler enforces the 256-byte search term limit and its filter binding budget. Model output has up to 20 rows with a 500-byte UTF-8 body prefix per row. Web output has up to 200 rows. Exact nanoseconds and 64-bit IDs travel as decimal strings. An empty page runs a second query under the same client deadline and reports the count of visible rows in the authorized window before text and filters.

Both reads enforce deletion exclusions. A row expires at the earlier of its §6 storage TTL and the deadline from the published project retention. Both deadlines use the logs table's UTC-second conversion. The tool returns the earliest deadline across rows in the web payload or across rows included in a nonzero candidate count. A zero-candidate count supplies no transient source. Dispatch uses the typed lease to set the §9 publication deadline. The model and web payloads contain only the public result fields. [Storage TTL](../../db/migrations/clickhouse/20261126000001_create_logs.sql) · [Turn projection](chat-turn-projection.md)

The native gate passed on Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11 and ClickHouse 26.3.72.6. It exercised two tenants, half-open windows, a 45-day policy, several stored row TTLs, physically retained expired rows, sanitized metadata, empty results, query and response ceilings, and deletion and policy changes while a ClickHouse response was held. [Executable fixture](../../services/api/chat/tools/search_logs/fixtures/verify.py)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql17/bin \
  python3 -B services/api/chat/tools/search_logs/fixtures/verify.py
```

The fixture uses the cached ClickHouse image and a temporary local PostgreSQL cluster. It applies the same migration and uses the same policy reader as the API. The gate checks foreign scope, missing and malformed policy, and a shortening of retention during a held ClickHouse read. [Retention migration](../../db/migrations/postgres/20261127111000_chat_log_retention.up.sql)

The live chat caller supplies the search configuration. Chat dispatch budgets for up to two ClickHouse queries, places `model_json` in the per-turn data block, and runs the shared redaction guard before model use.
