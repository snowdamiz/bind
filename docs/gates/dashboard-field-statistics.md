# Dashboard field statistics publication

The worker refreshes a seven-day UTC window with one scoped ClickHouse aggregate per event type. Each event publishes its complete live field inventory in one PostgreSQL transaction. A registry, privacy, visibility, or deletion change fences an aggregate that started under the older authority. The cache rejects obsolete snapshots, and reclassification clears stored top values.

## Local verification

The gate passed with pinned Mesh, PostgreSQL 17.11, and ClickHouse 26.3.72.6. The synthetic fixture covers 35 live fields across parser eras, an empty event, a field without a parser binding, and exact wide integer extrema. It observes one `bind.events` scan per event and zero scans on a repeat request at the same cutoff and authority. It also checks malformed aggregate rollback, a competing cutoff, tenant scope, and deletion, privacy, and generation races. [Worker fixture](../../services/worker/dashboard/tests/verify.py)

The real-journal fixture runs refresh and cached reads as `bind_worker`. It observes a journal writer waiting on the reader during both publication and cache retrieval, then verifies that the old cache is inaccessible after the writer commits. It also covers a deletion during a held ClickHouse response, a reader that waits behind a pending actor deletion, exact unsigned identities, the 1,024-record boundary, absent authority, pending selectors, project tombstones, and migration rollback and reapply.

The fixture registers the same daily schedule twice and starts the Mesh Jobs runner. The runner creates one UTC occurrence from the fixture's schedule cursor. A transport failure on the second event forces a retry. The retry reuses the first event's published head and scans only the second event.

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B services/worker/dashboard/tests/verify.py
```

The fixture starts a disposable PostgreSQL cluster and removes its ClickHouse Compose project and volume on exit. Set `PG_BINDIR` to the PostgreSQL 17 bin directory. Set `CLICKHOUSE_BIN` to a local ClickHouse 26.3.72.6 executable to run it without Docker.

## Activate the worker

1. Apply the PostgreSQL authority migration. Provision the `bind_worker` application pool and a ClickHouse reader with `bind_field_stats_role` on the project's placement. Set up the queue schema with `Jobs.migrate`.
2. Add worker `dashboard.field_stats` version 1 and queue `dashboard_field_stats` to the fresh-process runner. Route that worker to `handle_daily_field_stats` with the queue namespace, queue database URL, worker database URL, and the trusted resolver for the project's ClickHouse placement. [Jobs entry](../../services/worker/dashboard/field_stats_jobs.mpl)
3. Call `schedule_daily_field_stats` for each active project from trusted project lifecycle code. The schedule runs at midnight UTC and coalesces missed occurrences within one day. Each job uses the UTC midnight of the day it entered the queue, so retries keep the same cutoff. On project retirement, call `Jobs.control` with `action: "unschedule"` and name `dashboard.field_stats.<project_id>`.
4. In the dashboard agent's first-run load stage, call `refresh_scoped_field_stats` inline with the persisted run cutoff and the project's ClickHouse reader. Load the event results through `cached_field_stats` with a worker created by `field_stats_worker`. [Inline entry](../../services/worker/dashboard/field_stats.mpl)

The fixture proves the callable worker routes with local data. Service startup, project lifecycle registration, and the dashboard agent's first-run load stage still need production wiring.
