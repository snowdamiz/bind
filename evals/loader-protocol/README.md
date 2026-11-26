# Loader protocol evaluation

This is the executable model for T1.4.0. It uses Python 3.10 or later and the standard library. It runs without Mesh, R2, Postgres, or ClickHouse. The protocol is defined in [§6](../../docs/plan/06-ingest-storage.md). The backup assumptions come from [§15](../../docs/plan/15-reliability-operations.md), and the public failure cases come from [§17](../../docs/plan/17-testing-evaluation.md).

## Run and replay

Run these commands from the repository root.

```sh
python3 -B evals/loader-protocol/verify.py --named
python3 -B evals/loader-protocol/verify.py --controls
python3 -B evals/loader-protocol/verify.py --seed 42 --trace
python3 -B evals/loader-protocol/verify.py --schedules 1000000 --start 0 --jobs 12
```

The campaign runs each integer seed in the interval once. A fresh model and random generator are created for each seed. Worker count does not affect which schedules run. The output gives the profile distribution, the operations exercised, and how many schedules injected each interruption at each loader boundary. Replay a failing seed with `--seed N --trace`. Run one named case with `--named NAME --trace`.

Eight profiles vary input records, duplicate positions, landing and acknowledgement order, in-flight writes, lease turnover, token expiry, backfills, deletions, and restore timing. Within a load or replay, the scheduler can interrupt discovery, claim, read, batch selection, manifest preparation, submit, partition settlement, mark, and finish. Named schedules force narrower windows such as a pause after inspection and before submission. The campaign samples schedules and runs them to quiescence. It is bounded by the profiles and the legal actions they expose.

## Verification result

On Python 3.14.8, all 1,000,000 schedules in `[0, 1000000)` passed with 56,192,774 invariant checkpoints. All 26 named schedules passed. Each of the 16 negative controls failed at its expected invariant. Before the oracle fix, `logs-expire-during-pending-backfill` failed I2 at cutover with event `16777217`. With the fix it passes in 46 checkpoints.

## What the oracle checks

`model.py` defines storage and protocol transitions. `oracle.py` derives expected rows and charges from the original segment contents, claim order, and successful finish actions. When a generation opens, the oracle pins the eligible committed `rec_seq` values using its own frontier, TTL floor, and deletion journal. Cutover applies those pinned expectations. The runner checks the model after every action and once more after the drain.

| §6 invariant | Check |
| --- | --- |
| 1. Acknowledged logs | No duplicate logical identity or `rec_seq` at any readable checkpoint. After finish and after restore, every eligible record has its original identity and pinned parse. At drain, each acknowledged batch has a disposition. |
| 2. Visible events | At most one visible row per logical record and `rec_seq`. Each eligible committed record shows the expected loader parse or its published replacement. |
| 3. Billing | The ledger matches the bytes independently derived at the first eligible finish, by segment, project, and batch. Skipped copies and records contribute zero. |
| 4. Watermark | The published value never decreases. Unsettled objects and PUTs that can still land remain at or above the exclusive watermark. |
| 5. Rollups | For eligible, clean buckets, compare counts and log bytes or the distinct actor set to a fresh aggregation of visible base rows. After drain every eligible bucket must be clean. |
| 6. Deletion | A journal match is absent at every readable checkpoint, including late inserts, generation cutover, and reopen after restore. During restore the target serves no rows. |

## Named failures

| Plan case | Model schedule |
| --- | --- |
| ClickHouse, Postgres, or disk unavailable | `clickhouse-postgres-or-disk-unavailable` holds a claimed unit past expiry and then drains it. |
| R2 unavailable or gateway crash before acknowledgement | `r2-down-or-gateway-crash-before-ack` discards an unresolved PUT and retries the same batch. |
| PUT landed after timeouts and SDK retry | `timed-out-put-lost-response-and-retry`, `retry-discovered-after-batch-owner-expiry` |
| Delayed stream and watermark | `out-of-order-stream-and-late-put-after-idle` |
| Crash inside an insert, between tables, or after token expiry | `crash-inside-insert-across-20-partitions`, `crash-between-logs-and-events`, `unmarked-part-after-dedup-window` |
| Standby takeover with a resumed holder or an admitted request | `paused-holder-resumes-after-token-expiry`, `old-server-write-completes-during-takeover` |
| Poison or repeated crashes | `corrupt-object-and-one-bad-record-among-1000`, `isolate-record-after-three-crashes` |
| Live backfill with late records, a new snapshot, or a re-parse of 1,000 rows | `backfill-live-late-strict-and-expired-source`, `crash-then-new-snapshot-and-skipped-version`, `heartbeat-records-frontier-after-registry-refresh`, `reparse-1000-and-drain-rollups`, `late-record-invalidates-closed-rollup-bucket` |
| Source logs expire during an open generation | `logs-expire-during-pending-backfill` keeps the previous parse for a log that expired before the generation opened and replaces the parse for one that expired afterward. |
| Delete during a write or generation retry | `delete-during-in-flight-insert`, `delete-during-hidden-generation-retry`, `dirty-rollup-cannot-lose-newer-invalidation` |
| Restore an older ClickHouse backup against newer Postgres | `restore-older-clickhouse-with-deletion-and-cutover`, `restore-drains-old-writes-and-resets-pending-backfill` |
| Exact membership, global ordinals, and event-time bounds | `partition-probe-must-check-membership`, `global-ordinals-and-project-scoped-batches`, `event-time-bounds-and-retention-pin` |

Each negative control disables one safeguard in a named schedule and requires a specific invariant violation. The controls cover all six invariants. The repository describes the three prior review rounds in aggregate. Their transcripts and exact reproducers are unavailable here, so the named schedules map to the published plan and to counterexamples found in this evaluation.

## Coverage limits

The random profiles omit log expiry and rely on named schedules for stale admission tickets, successor recovery while a predecessor insert is pending, snapshot publication during a unit, partial partition loss, and rollup installation after a concurrent invalidation. The restore visibility check covers the simulated read path. The rollup check uses the model's bucket maturity and visible rows, and the event check verifies identity and version.

## Assumptions and open gates

- A registered stream has an authoritative order and a nondecreasing flush clock. The model abstracts identical PUT retries into one logical request and models replay payload availability. The stream-fence gate exercises same-slot closure and in-place payload retirement on MinIO. Live R2 qualification remains open. [Stream-fence gate](../gates/stream-fence/README.md)
- Postgres transactions and ClickHouse partition writes are atomic steps. The model can fence insert admission by epoch, wait for admitted requests to settle, and inspect exact part membership on a target that sees every settled write. The ClickHouse writer fence remains open, including admission, drain after a lost response, and authoritative reads under replica lag and token eviction. The load simulation uses integer minutes, small chunks, and fixed segment-count grouping. Named fixtures exercise 20 daily partitions and 1,000 records. Wall-clock deadlines, throughput, watchdogs, backoff, and alert delivery belong to live tests.
- The model keeps durable batch owners after the hot index expires. The planned index needs sizing. A retry reuses its project's batch ID and the same records. One fixture template can be corrected, and each record maps to one event. Parsing, field type checks, version selection by release, byte calculation, poison isolation mechanics, and OTLP and SDK transports use fixture inputs or depend on later tasks.
- The model uses stable project and actor identities for deletion, with exact domain sets in place of HyperLogLog state. The read filter, deletion epoch in caches, field-value deletion, physical removal, and retention jobs need integration tests. The model permits physical purge after outstanding work drains and simulates log expiry separately. Recovery excludes rows deleted by the journal while it preserves the original ledger.
- Restore supplies an older ClickHouse image, current Postgres metadata and journal, and R2 segments from the replay cut. The scenario pins the janitor and assumes enough data to rebuild published generations. The model checks readiness under those inputs. Backup tooling, storage lifetimes, selective operator repair, and losses outside the replay horizon belong to the restore drill.
- §17's OpenRouter and native tree-sitter failures are separate from the loader state machine. Real-stack nightly replay and storage qualification are later tasks.
