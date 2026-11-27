# T7.2 search_logs

`SearchLogs.search_logs(pool, config, scope, invocation)` takes a checked `ChatToolCall` and an authenticated `ChatToolScope`. Configure the `bind_chat` ClickHouse reader and a trusted PostgreSQL statement that takes the authorized project as `$1` and returns one `days` value from the current project retention policy. The tool reads policy and deletion exclusions in the transaction that authorizes the thread, then rechecks membership, policy and deletion epoch before returning either payload. [Tool package](../../services/api/chat/tools/search_logs/search_logs.mpl)

The default covers the 24 hours before the turn cutoff. Explicit windows must fit inside project retention and end at or before the cutoff. The canonical logs compiler enforces the 256-byte search term limit and its filter binding budget. Model output has up to 20 rows with a 500-byte UTF-8 body prefix per row. Web output has up to 200 rows. Exact nanoseconds and 64-bit IDs travel as decimal strings. An empty page runs a second query under the same client deadline and reports the count of deletion-visible rows in the authorized window before text and filters.

The native gate passed on Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11 and ClickHouse 26.3.72.6. It exercised two tenants, exact time boundaries, a 45-day policy, sanitized metadata, empty results, query and response ceilings, and real deletion and policy changes while a ClickHouse response was held. [Executable fixture](../../services/api/chat/tools/search_logs/fixtures/verify.py)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql17/bin \
  python3 -B services/api/chat/tools/search_logs/fixtures/verify.py
```

The fixture uses the cached ClickHouse image and a temporary local PostgreSQL cluster. A fixture-only grant lets `bind_api` read the project's retention from the published loader policy snapshot.

Chat dispatch supplies the production retention statement and budgets for up to two ClickHouse queries. It places `model_json` in the per-turn data block and runs the shared redaction guard before model use.
