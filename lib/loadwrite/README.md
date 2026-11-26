# Loader write dispatcher

Build the dispatcher as a native executable with `meshc build lib/loadwrite --output .build/load-write-dispatcher`. The loader submits prepared units through `LoadProcessor` when `BIND_LOADER_REQUEST_WRITES=true`. The processor calls the existing finish check once the ordered marks are present. The finish transaction still owns settlement.

Provision the PostgreSQL login `bind_load_dispatcher` before applying the authority migration. Run the dispatcher as a separate process with `BIND_WRITE_DATABASE_URL`, `BIND_WRITE_TARGET_INCARNATION`, `BIND_WRITE_INGRESS_GENERATION`, `BIND_WRITE_READER_PASSWORD`, and `BIND_WRITE_WRITER_PASSWORD`. Only that process receives the generation's INSERT credential. The loader's PostgreSQL login can request work using its lease holder and epoch.

The schema owner registers a frozen target and maps each shard to its incarnation in `loader_write_shards`. The unit planner must pin that incarnation before handing off a manifest. A projection is a JSON object of ClickHouse columns. The dispatcher supplies `rec_seq`, `project_id`, `ts`, pinned `retention_days`, and generation zero for events.

Keep the target frozen until the deployment can prove all of the following.

- The configured HTTPS endpoint reaches the same direct replica for writes, membership probes, and the unsampled query log. The target record pins server UUID and both Keeper replica paths. Loopback HTTP supports disposable fixtures.
- The current generation's INSERT credential belongs exclusively to the dispatcher. Other writers, including backfill, cannot change the loader's membership. The recovery credential can see all relevant base rows and query-log entries and flush the query log.
- Retention, deletion, and other physical removals preserve the membership of unfinished units throughout recovery. PostgreSQL preserves committed admission records across failover.

Once those conditions hold, record their evidence in the target's `qualification` and clear `frozen`. Each admission grants one physical query ID. Missing terminal evidence blocks the shard. Keep query-log evidence until the dispatcher records it in PostgreSQL.

After loss of terminal evidence, freeze the entire target. Revoke the old ingress credential, stop and restart the same intact ClickHouse replica, verify that the old credential fails, and synchronize the original replica. The schema owner can then call `loader_write_record_restart` with the old generation, a fresh writer identity, and the observed barrier evidence. That leaves the target frozen. Qualify the new ingress before reopening, then start the dispatcher with the new generation and credential. Recovery probes the pinned replica before issuing any repair. Replica promotion, restore, distributed inserts, and async inserts require their own qualification.

Run the implementation fixture with disposable PostgreSQL, two ClickHouse replicas, and Keeper.

```sh
uv run --script lib/loadwrite/tests/verify.py .build/load-write-dispatcher
```

Use `--ddl-root /path/to/db/migrations/clickhouse` when the T1.1.3 table migrations are in a sibling worktree.

The compiled dispatcher passed this fixture with PostgreSQL 18.7, ClickHouse
26.3.72.6, and Keeper. It recovered 40 expected records once per table across
20 daily log partitions and the corresponding event partitions. Duplicate or
misplaced rows kept the shard blocked. The restart check revoked the old
credential, restarted the same replica at its pinned endpoint, and repaired
only the missing rows under the new credential.
