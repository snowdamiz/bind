# Loader configuration

`BIND_LOADER_REQUEST_WRITES` defaults to `false`. With writes enabled, a loader processes its earliest unsettled unit and hands the prepared manifest to the separate Mesh dispatcher. PostgreSQL checks target qualification at pin, handoff, and finish. The loader holds its shard lease through finish. [Dispatcher qualification](../../lib/loadwrite/README.md)

## Payload retirement

`BIND_LOADER_RETIRE_PAYLOADS` defaults to `false` and is independent of load processing. Each enabled shard scans up to 16 candidates per poll under its current lease. It stops starting candidates after two seconds and resumes the scan after the last candidate it examined. An in-flight request keeps its normal timeout.

PostgreSQL requires separate store and recovery approvals for the configured store, a currently settled unit whose first finish was at least 168 hours ago, and no restore pause. The loader preserves unloaded and quarantined payloads. Once PostgreSQL commits an admission, the loader uses the verified payload's ETag to replace it with a zero-byte marker at the same key. [Retirement migration](../../db/migrations/postgres/20261126202203_load_retirement.up.sql)

A restore waits for `loader_pause_retirement` to return `ready` for its replay cut. An unknown PUT outcome leaves its admission pending until the restore operator verifies the drain and records the outcome. A cut that includes a retired payload returns `replay_payload_retired`.

## PostgreSQL inputs

The PostgreSQL migration runner applies [the load policy migration](../../db/migrations/postgres/20261126215254_load_policy.up.sql) after the load-finish migration.

Each row in `loader_raw_snapshots` is an immutable published version. The greatest version is the current snapshot. Its `projects` object maps project IDs to `registry_empty` and `logs_retention_days`. The registry and retention publisher must supply the complete version in one insert. The loader pins the version and the relevant projects' retention with the unit and the shard's qualified target. A project with a populated registry requires a parser path before its unit can be pinned.

### Delete admission and replay

Apply the loader admission migration after the deletion journal and before running the loader and dispatcher with writes enabled. The loader requires live journal authority for every project in a pinned unit. Missing authority and unresolved actor or field requests hold the unit. A whole-project tombstone takes precedence. Exact requests match the project and the original UInt64 `rec_seq`, including on replay. The project policy publisher still supplies `loader_raw_project_states` and retention for new pins. Physical cleanup must coordinate removal of project metadata with retained segments that still need a pin. [Admission migration](../../db/migrations/postgres/20261127022000_loader_deletion_admission.up.sql)

Preparation locks the shard and then takes `FOR SHARE` on the journal project rows in project order, before locking the legacy state. The dispatcher uses the same order after locking its qualified target. Journal append takes `FOR UPDATE` on the same project row. Append uses PostgreSQL `READ COMMITTED` so it can record a send that commits while append waits for the lock.

The dispatcher checks the journal again when it commits the `reserved` to `dispatched` transition. If deletion commits first, the dispatcher drains the reservation as unsent and probes before making a new repair. If the send permit commits first, the HTTP request may still arrive. The journal records the intersection of the request and the admitted identities in the same transaction as the deletion.

Drain ambiguous attempts through the existing query log or restart barrier. When the dispatcher probes for the next repair, a journal exclusion satisfies the corresponding original position even if cleanup has removed the row. The dispatcher still rejects duplicates and unexpected partition membership. It preserves the manifest, the original payloads, and existing attempt tokens. First finish bills the surviving source records. Replay retains the original ledger and uses the frozen manifest totals for completion.

The cleanup worker can read `loader_deletion_cleanup` with the request's organization and project scope. The view names the target incarnation, ingress generation, unit, attempt, partition, and affected identities. Wait for terminal evidence, drained writes, and settlement of the affected units before the second pass. Actor and field requests need a resolver that can enforce the same match on future raw records and replay. Physical cleanup must remove affected rows, prior install samples, and retained source copies as required by the deletion policy. Restore must use the live journal before it opens writes or reads. The read and cache filters, generation drain, and physical cleanup are separate T10.7 work. [Deletion contract](../../docs/plan/06-ingest-storage.md#retention) · [Restore and replay contract](../../docs/plan/06-ingest-storage.md#restore-and-replay)

### Hosted fixture

Apply the snapshot source migration before enabling load processing. It marks existing receipts as `raw_only`. A registry claim saves the `registry` source and one observed global registry version. The claim also freezes retention and the hosted policy and release decisions. The loader checks version order within each source and uses the saved source on replay. The down migration refuses to run while registry receipts exist. [Snapshot source migration](../../db/migrations/postgres/20261126234336_loader_snapshot_sources.up.sql)

`BIND_LOADER_HOSTED_FIXTURE=true` requires explicit writes, a loopback HTTP object store, and disposable credentials supplied without `CREDENTIALS_DIRECTORY`. PostgreSQL still requires the shard's qualified write target and active lease. The fixture provisions `loader_hosted_project_policy` with default field policy and an explicit no-repo decision. A row in `loader_hosted_release_authority` identifies a known project, service and release. Its JSON object maps stable template IDs to exact parser versions from the pinned publication. With no release row and an explicit no-repo decision, the loader may select the newest active parser. All other missing release authority fails preparation when required.

The loader uses the published matcher cache for SDK literal, object-shape, and prefix matches. An exact SDK match takes precedence over a supplied call site. An unmatched record can take the raw path when it has no call site and the saved authority identifies an unknown release for a no-repo project. A parser miss after route resolution halts preparation. The loader stops before preparing either row for any edge capture, unresolved call site, unsupported field policy, missing required hash keys, or route that requires stage 3. Production hosted qualification is open.

## Credentials

With `CREDENTIALS_DIRECTORY` set, the loader reads these credential files from that directory.

- `loader_database_url` connects as `bind_loader`.
- `r2_segments_access_key_id` and `r2_segments_secret_access_key` authorize the loader's object-store operations over TLS.
- `stream_register_database_url` and `stream_register_token` enable authenticated stream registration. Supply both to run that route.

ClickHouse credentials belong to the dispatcher. The loopback fixture passes disposable loader credentials through its environment and uses HTTP for MinIO.

## Prometheus metrics

`GET /metrics` uses `public.loader_metrics(shard_id)` to read PostgreSQL when a loader database is configured. It returns HTTP 503 if the read fails. All samples are gauges.

| Metric | Labels | Source |
| --- | --- | --- |
| `bind_loader_lag_seconds` | `shard` | Age of the shard's published watermark at scrape time. A shard with no open streams reports zero. |
| `bind_loader_completed_rows_per_second` | `shard`, `table` (`logs` or `events`) | Committed row counts from load units first finished in the last 60 seconds, divided by 60. Retries retain the first finish time. |
| `bind_loader_oldest_unclaimed_segment_age_seconds` | `shard` | Age of the oldest verified data slot still awaiting an ordinal. Discovery records the slot through `public.loader_observe_segments`. Claim removes the observation in the same transaction. An empty queue reports zero. |

Use `bind_loader_lag_seconds` for loader lag and `bind_loader_oldest_unclaimed_segment_age_seconds` for the 10-minute and one-hour thresholds. A segment behind a listing gap ages from its first persisted discovery, and an object outside the observed listing has no discovery timestamp yet.

## systemd watchdog

The `Type=notify` unit sets `WatchdogSec=60s`. The loader sends `READY=1` after the first live lease confirmation and `WATCHDOG=1` on succeeding confirmations while systemd enables its watchdog. `public.loader_confirm_lease(shard_id, holder)` reads the remaining time for this process's lease without extending it. The native sender deducts the elapsed PostgreSQL round trip before sending from the loader PID.

`scripts/build-services` prepares the notification archive. For a direct `meshc build services/loader`, first run `services/loader/notify/build.sh` and the usual codec build. Apply the loader discovery, metrics, and lease confirmation migrations before deploying the binary.

## Local service check

`tests/process.py` provisions disposable PostgreSQL, MinIO, and ClickHouse replicas. It qualifies the fixture target through the dispatcher fixture and sends the same batch through two gateway processes so both copies reach the loader. It checks logs, marks, one ledger charge, and retirement of both streams. It takes the three executables built with the pinned compiler.

```sh
meshc build lib/loadwrite --output .build/bin/dispatcher
uv run --script services/loader/tests/process.py .build/bin/gateway .build/bin/loader .build/bin/dispatcher
```

Pass `--outage` to stop the disposable ClickHouse writer while the gateway and loader stay up. The check samples lag during the outage and after settlement resumes. `tests/verify.py` checks the notification datagrams with a local Unix socket, including a delayed confirmation across lease takeover.

Run the deletion fixture with the compiled loader and dispatcher, a local MinIO binary, PostgreSQL, `aws`, and `zstd`.

```sh
PG_BINDIR=/path/to/postgresql/bin python3 -B services/loader/tests/deletion.py \
  .build/bin/loader .build/bin/dispatcher --minio-bin /path/to/minio
```

The fixture passed on PostgreSQL 17.11 with the pinned Mesh compiler. It checked existing attempt backfill, both lock orders, project and exact deletion before prepare and send, and a lost acknowledgment with a durable cleanup receipt. Replay wrote byte-identical surviving output and preserved the original ledger. Missing and pending authority blocked admission. The fixture uses a loopback writer to control HTTP and query-log outcomes. ClickHouse replica and physical cleanup qualification remain separate.

For the hosted check, build the four executables with the pinned compiler at optimization level 0 after preparing the codec and notification archives.

```sh
mkdir -p .build/bin
meshc build services/gateway --opt-level 0 --output .build/bin/gateway
meshc build services/loader --opt-level 0 --output .build/bin/loader
meshc build lib/loadwrite --opt-level 0 --output .build/bin/dispatcher
meshc build lib/registry/tests/publish --opt-level 0 --output .build/bin/publish
uv run --script services/loader/tests/process.py .build/bin/gateway .build/bin/loader .build/bin/dispatcher \
  --hosted-publisher .build/bin/publish
```

The hosted check publishes two active parser versions, sends SDK captures through Gateway and MinIO, and reads typed slots and entities from ClickHouse after dispatcher settlement. It reconstructs the pre-manifest boundary in the disposable database, advances the publication and policy, and compares the regenerated manifest payloads with the original. It also exercises a migrated raw-only receipt and verifies that a protected capture produces neither row nor a ledger charge.

The retirement gate also builds the loader and checks the default, the sweep bounds, and restore pause and drain against disposable stores. [Retirement gate](../../lib/loadjanitor/tests/verify.py)
