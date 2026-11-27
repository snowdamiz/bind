# Dashboard field statistics publication

The worker refreshes a seven-day UTC window with one scoped ClickHouse aggregate per event type. Each event publishes its complete live field inventory in one PostgreSQL transaction. A registry, privacy, visibility, or deletion change fences an aggregate that started under the older authority. The cache rejects obsolete snapshots, and reclassification clears stored top values.

The pinned gate passed on PostgreSQL 17.11 and ClickHouse 26.3.72.6. It verified 35 live fields across parser eras, an empty event, a field without a parser binding, exact wide integer extrema, and one `bind.events` read for each event. It also covered retry, malformed aggregate rollback, a competing cutoff, tenant scope, deletion and PII races, and migration rollback and reapply. [Worker fixture](../../services/worker/dashboard/tests/verify.py)

The fixture supplies a synthetic deletion authority that locks its project head through publication. The production deletion adapter, daily scheduling, and first-run caller still need to be connected.

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B services/worker/dashboard/tests/verify.py
```

The fixture starts and removes a disposable Compose project. Set `CLICKHOUSE_BIN` to a local ClickHouse 26.3.72.6 executable to run it without Docker.
