# Dashboard field statistics publication

The worker refreshes a seven-day UTC window with one scoped ClickHouse aggregate per event type. Each event publishes its complete live field inventory in one PostgreSQL transaction. A registry, privacy, visibility, or deletion change fences an aggregate that started under the older authority. The cache rejects obsolete snapshots, and reclassification clears stored top values.

## Local verification

The gate passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11, and ClickHouse 26.3.72.6. The synthetic fixture covers 35 live fields across parser eras, an empty event, a field without a parser binding, and exact wide integer extrema. It observes one `bind.events` scan per event and zero scans on a repeat request at the same cutoff and authority. It also checks malformed aggregate rollback, a competing cutoff, tenant scope, and deletion, privacy, and generation races. [Worker fixture](../../services/worker/dashboard/tests/verify.py)

The real-journal fixture runs refresh and cached reads as `bind_worker`. It observes a journal writer waiting on the reader during both publication and cache retrieval, then verifies that the old cache is inaccessible after the writer commits. It also covers a deletion during a held ClickHouse response, a reader that waits behind a pending actor deletion, exact unsigned identities, the 1,024-record boundary, absent authority, pending selectors, project tombstones, and migration rollback and reapply.

The gate builds and starts the production `worker` binary. It recovers schedules for two existing projects, preserves a schedule cursor across restart, and rejects a project paired with the wrong organization. Moving the fixture cursors makes both UTC-midnight occurrences due. The gate observes a separate Jobs attempt process and verifies the two projects' published counts and the dedicated reader's ClickHouse scope. A transport failure forces a retry that keeps the original cutoff and scans only the unfinished event. A project owner submits a deletion through the existing API database interface. The running worker discards queued work for the tombstoned project and removes its schedule while the other schedule stays active.

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B services/worker/dashboard/tests/verify.py
```

The fixture starts a disposable PostgreSQL cluster and removes its ClickHouse Compose project and volume on exit. Set `PG_BINDIR` to the PostgreSQL 17 bin directory. Set `CLICKHOUSE_BIN` to a local ClickHouse 26.3.72.6 executable to run it without Docker.

The app profile regression also passed with the assembled worker and a separate disposable PostgreSQL 17.11 cluster. [App profile gate](app-profile.md)

## Activate the worker

1. Apply the PostgreSQL authority migration. Initialize a Jobs database for the placement with `Jobs.migrate`. Use one queue database per placement because the worker owns the `bind-dashboard-field-stats` namespace in that database.
2. Provision the `bind_field_stats` ClickHouse login with the existing `bind_field_stats_role` on the assigned cluster. Use the trusted worker's systemd credential delivery to install the following credentials.

   | Credential name | Value |
   | --- | --- |
   | `field_stats_queue_database_url` | URL for the placement's Jobs database |
   | `field_stats_database_url` | Application database URL for the scoped `bind_worker` login |
   | `clickhouse_field_stats_password` | Password for `bind_field_stats` |

3. Put `BIND_FIELD_STATS_PROJECTS_FILE` in the trusted worker's configuration. Point it to an operator-managed file readable by the worker. The JSON array contains `project_id` as a positive UInt32 and `org_id` as a lowercase UUID. Include each project once. The file limit is 65,535 bytes. Replace the file atomically when assignments change. Replicas sharing the queue database need the same assignments.
4. Set `BIND_FIELD_STATS_CLICKHOUSE_URL` to the assigned cluster's bare HTTPS origin or its loopback HTTP proxy. For private ClickHouse certificates, use the Envoy listener that verifies the internal CA and server identity. The staging listener for its single placement is `http://127.0.0.1:18123`. [ClickHouse transport gate](logs-staging-transport.md)

On startup and every 30 seconds after a completed pass, the trusted worker checks each assignment against PostgreSQL project scope and deletion authority. It registers `dashboard.field_stats.<project_id>` at UTC midnight for eligible projects and removes schedules for retired or unassigned projects. The runner handles `dashboard.field_stats` version 1 on `dashboard_field_stats` in a fresh process. The schedule coalesces missed occurrences within one day. Retries reuse the UTC midnight of the original job's admission day. [Worker startup](../../services/worker/dashboard/field_stats_service.mpl)

The current worker interfaces can check a known project and organization but expose neither an active-project inventory nor the plan's per-project ClickHouse placement pointer. Operators must supply the approved assignments for existing and newly created projects. The private deployment still needs the placement file, dedicated reader credential, and Jobs database. The dashboard agent's first-run load stage has its own integration task. [Inline refresh](../../services/worker/dashboard/field_stats.mpl)
