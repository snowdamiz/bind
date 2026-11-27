# T8.2 batched built-in alert reads

`AlertBatch.AlertBatch.read_alert_rollups` takes due observations for one authorized project. Each scalar set with the same rollup table, start, and horizon shares one ClickHouse statement. Give each observation a unique key, including the current and prior observations for a change rule. Results sort by key. The reader uses half-open UTC minute ranges and assigns scalar aliases in key order. It binds project and time as `UInt32`, event and template IDs as `UInt64`, and text as UTF-8 hex. [Mesh reader](../../lib/query/alert_batch/alert_batch.mpl) · [Plan §12](../plan/12-alerts.md)

| Built-in | Source and value |
| --- | --- |
| `log_count` | `template_counts_1m`. Sum `record_count` over the rule scope. |
| `error_count` | `template_counts_1m`. Sum `record_count` for severity 17 or higher. |
| `error_rate` | `template_counts_1m`. Divide the error count by the scoped record count and multiply by 100. |
| `event_count` | `template_counts_1m`. Sum scoped records with a nonzero `event_id`. The adapter must certify the projection against published event visibility. |
| `active_actors` | `event_counts_1m`. Merge `uniqHLL12` states from nonzero event IDs with positive event counts. The effective delay is at least five minutes. The entire window ends at least three minutes behind the settled shard watermark. |

Scalars return `None` when their qualifying rows are absent. A matching scope with records below severity 17 returns zero for `error_count` and `error_rate`. Counts keep their full `UInt64` precision. Actor counts inherit the producer's approximate distinct count.

Each breakdown runs its own query, even when another rule has the same dimensions. It returns at most 50 groups ordered by descending metric value and ascending physical group keys. An empty breakdown returns an empty list. Group keys follow the supplied dimension order. Numeric keys are canonical decimal strings. Template rollups support `env`, `service`, `event`, `template`, and `severity`. Actor rollups support `env` and `event`. The adapter resolves registry IDs before passing numeric filters.

## Authority and worker inputs

The worker adapter supplies authorized project placement, effective delay, resolved windows, and a trusted `RollupAuthority` callback. The callback runs before and after each ClickHouse statement. It returns the current `DeletionDecision`, the shard's settled watermark, and coverage for the exact project, table, and window on the serving replica. Coverage must include empty minutes and every key the query can read. [Deletion reader](../../lib/query/deletion_journal.mpl) · [Rollup publication](event-rollups.md)

The coverage revision must change across an overlapping invalidation or rewrite, including a bucket that became dirty and was rebuilt between checks. An epoch returned by `event_rollup_verified_epoch` covers one key. The adapter also needs a complete discovery frontier and a revision or read fence that detects intervening writes. For `event_count`, `template_event_counts_current` certifies that the template rollup's event classification still agrees with the visible generation. Use absent coverage when these facts cannot be established. The checked-in writer publishes per-bucket verification. The project-wide coverage adapter and worker wiring remain open.

`RollupRead` carries the checked deletion epoch for the subsequent state write. The worker owns the stale-watermark hold, scheduling, concurrency, and the state-write guard. `Hold` suppresses observation for a deleted project or unavailable journal. `BaseRead` directs the worker to scoped visible events, scoped logs, or the original IR query. The fallback must obtain current authority and use the same range. Resolved record exclusions always route to base reads because this reader cannot apply record IDs to aggregate rows. `ReadFailed` represents a ClickHouse or result error and leaves the evaluation without an observation.

The rollup login receives only `bind_alert_eval_role`. Its profile caps queries at two seconds and 50 million rows read and throws on limit overflow. The client uses the same two-second deadline, sends the project as the tenant setting and quota key, and waits for the complete response. A batch accepts up to 100 observations and 6,000 bytes of URL bindings. The worker needs its own bounded base reader for fallback execution. [Settings migration](../../db/migrations/clickhouse/20261127075201_create_bind_alert_eval_profile.sql)

## Local gate

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
	PG_BINDIR=/path/to/postgresql/bin python3 -B lib/query/alert_batch/fixtures/verify.py
```

The fixture builds Mesh and starts disposable PostgreSQL and ClickHouse. It applies the committed ClickHouse migrations, seeds synthetic rollups, and records the requests sent to ClickHouse. Set `CLICKHOUSE_BIN` to use a native ClickHouse 26.3.72.6 binary in place of Docker Compose. [Executable fixture](../../lib/query/alert_batch/fixtures/verify.py)

The gate passed on ClickHouse 26.3.72.6 and PostgreSQL 17.11 with Mesh 0.1.8. The main fixture used eight requests for 20 observations: four scalar statements and four independent breakdowns. Reversing the inputs produced identical statements, bindings, and observations. The fixture verified exact counts and IDs, both tenant scopes, and the server's time and row limit errors. A committed deletion during a held response forced a fallback. Later requests with exclusions, a pending selector, or a project tombstone issued zero ClickHouse reads. The fixture confirmed that the aggregate rows remained in storage.
