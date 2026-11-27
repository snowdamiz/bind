# First structured events

`admit_first_structured_events` takes the worker pool and a `DashboardRunRef`. Reuse the run UUID to recover the stored receipt after an admission retry. The receipt reports a first finish time in epoch nanoseconds, a count of published event types capped at three, and a structured event count capped at 200. DashboardRuns applies the volume or ten-minute rule under the project and deletion locks. [Mesh producer](../../services/worker/dashboard/first_events/first_events.mpl) · [DashboardRuns](dashboard-runs.md)

The producer counts event rows in settled, registry-pinned loader manifests. Each row must belong to a charged segment in the same project and pass the deletion journal's record exclusions. The earliest qualifying unit's `first_finished_at` starts the grace period. Loader restore and replay preserve that timestamp. The registry count uses distinct event type IDs with live, active or provisional parser specs. Live membership also covers publications that predate the registry's `published_at` column. [Loader finish](../../db/migrations/postgres/20261126202202_load_finish.up.sql) · [Producer query](../../db/migrations/postgres/20261127085325_dashboard_first_events.up.sql)

The source boundary is historical loader settlement. Raw-only receipts leave the trigger unready. ClickHouse query visibility, retention, and events added by backfill or correction are outside the manifest count. The registry projection used by the loader currently requires the hosted fixture, and its production qualification is open. The worker bounds the operation with a five-second statement timeout. Large histories can exhaust that timeout before the read completes. [Loader source and hosted qualification](../../services/loader/README.md)

## Automatic wake

The trusted dashboard Jobs service polls its placement file and reads settled loader metadata with one project in flight. It waits five seconds between passes and pauses 50 milliseconds after each project read. A larger placement takes longer to sweep. The metadata read has a one-second statement timeout. Busy projects, quota limits, and errors delay that project's next attempt. The worker waits for the poller before it closes the Jobs pool. [Dashboard Jobs service](../../services/worker/dashboard/jobs/dashboard_run_service.mpl)

The metadata probe uses charged segments and an index of settled registry units with event rows. It skips projects whose first run already exists and projects without qualifying unit metadata. A mixed-project unit can wake a project that only contributed raw rows. After `not_due`, the worker waits for a different wake key before calling admission again. The key tracks the candidate units, elapsed ten-minute deadlines, the registry snapshot, and the deletion epoch. Each candidate deadline can wake the project even when the loader has stopped writing. [Wake query](../../db/migrations/postgres/20261127111015_dashboard_first_events_wake.up.sql)

Polling avoids a loader callback or a wake write in the settlement transaction. PostgreSQL maintains the partial index on structured settlement, and the worker still reads candidate metadata on each pass until the project triggers. Large metadata histories can hit the probe timeout and delay admission. The wake key lives in the worker, so restart can repeat a negative check. The run UUID is fixed per project, and the same transaction commits the authoritative admission and the arrange job. [Assembled worker gate and production prerequisites](dashboard-run-jobs.md)

## Native fixture

The fixture passed with PostgreSQL 17.11 and the Bind Mesh pin `61f423a8`. It drives the compiled producer, the PostgreSQL loader pin and finish functions, and the dispatcher mark authority. It seeds publication rows and supplies disposable dispatcher acknowledgements. The cases cover prepared and settled units, mixed tenants, both trigger branches, zero run rows while unready, restore and replay, record exclusions, and a concurrent project tombstone. [Fixture](../../services/worker/dashboard/first_events/tests/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/worker/dashboard/first_events/tests/verify.py
```
