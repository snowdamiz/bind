# Loader protocol evaluation

This is the executable model for T1.4.0. It uses Python 3.10 or later and the standard library. The schedule simulator runs without Mesh, R2, Postgres, or ClickHouse. A separate [Mesh transition theorem package](mesh/README.md) supplies active scalar laws and compiled regression test sources. The protocol is defined in [§6](../../docs/plan/06-ingest-storage.md). The backup assumptions come from [§15](../../docs/plan/15-reliability-operations.md), and the public failure cases come from [§17](../../docs/plan/17-testing-evaluation.md).

## Run and replay

Run these commands from the repository root.

```sh
python3 -B evals/loader-protocol/verify.py --named
python3 -B evals/loader-protocol/verify.py --controls
python3 -B evals/loader-protocol/verify.py --seed 17 --trace
python3 -B evals/loader-protocol/verify.py --schedules 2000 --start 0 --jobs 4
# Full gate on a suitably provisioned runner (use fork-exec on Acid cloud):
python3 -B evals/loader-protocol/verify.py --schedules 1000000 --start 0 --jobs 4
```

The campaign runs each integer seed in the interval once. A fresh model and random generator are created for each seed. Worker count does not affect which schedules run. The output gives the profile distribution, operations exercised, how many schedules injected each interruption at each loader boundary, and per-schedule counts of independently observed expiry/backfill conditions (not just action calls). Replay a failing seed with `--seed N --trace`. Run one named case with `--named NAME --trace`.

Nine profiles vary input records, duplicate positions, landing and acknowledgement order, in-flight writes, lease turnover, token expiry, backfills, deletions, and restore timing. Within a load or replay, the scheduler can interrupt discovery, claim, read, batch selection, manifest preparation, submit, partition settlement, mark, and finish. Named schedules force narrower windows such as a pause after inspection and before submission. The campaign samples schedules and runs them to quiescence. It is bounded by the profiles and the legal actions they expose.

Profile 8 deliberately includes eligible source rows both before and after an expiry cutoff, other templates, edge records and multiple day chunks. It varies the generation start, version jumps, chunk order, fills/marks before and after TTL advance, a repeated lower TTL cut, live late arrivals, deletion, restore during a pending generation, retries, subsequent corrections and restore after publication. The oracle counts actual expired committed identities excluded before open, pinned identities expiring while pending (before fill, after fill or mark), still-visible replacements published for expired inputs, and other exercised conditions. The profile change alters the seed mapping for the campaign; use the historical tree to replay a historical seed, the current tree for current seeds.

## Verification result

**Historical receipt, not a result for this revision.** Recovered the five source files from `6459afa605a0cd822415079fd8a4e872e797e668` (incorporating the expiry oracle correction). Its README reports that on Python 3.14.8, all 1,000,000 schedules in `[0, 1000000)` passed with 56,192,774 invariant checkpoints. All 26 named schedules passed. Each of the 16 negative controls failed at its expected invariant. Before the oracle fix, `logs-expire-during-pending-backfill` failed I2 at cutover with event `16777217`. With the fix it passed in 46 checkpoints. The eight historical random profiles did not exercise log expiry. This [verbatim receipt with source blob identities](evidence/historical-6459afa.txt) is retained, not extrapolated to the changed simulator.

**Recovery focused checks (2026-12-01, Python 3.13.16):** 27 named schedules passed; 23 single-defect negative controls failed with the intended invariant and diagnostic (16 distinct passing paired baseline schedules). 2,000 schedules in `[0, 2000)` passed with 136,598 invariant checkpoints. The fixture check validates 172 Mesh regression vectors against the simulator decision functions, not compiled Mesh execution. See [exact output and coverage](evidence/recovery-focused.txt) and the [gate report](../../docs/gates/loader-protocol.md).

The expanded million-schedule campaign was attempted only via `t3 fork-exec`, which rejected the host (exit 75); no schedules ran in that invocation. The current million-schedule gate and Mesh tests/verification/proof replay remain **NOT RUN**. The historical receipt and focused sample cannot qualify them.

## What the oracle checks

`model.py` defines storage and protocol transitions. `oracle.py` keeps its own action-input journal: PUT contents, clocks, landed/pending slots, discovery order and ordinal allocation, snapshot/retention pins, first-copy selection, successful finishes, frontier, journal, logical TTL and published membership. Its expected rows and ledger never use the model's manifests, generation chunks, owner index, visible data, tokens, clock or policy values. Claim and acknowledgement receipts are checked against that journal. When a generation opens, the oracle pins eligible committed `rec_seq` values using its own frontier, TTL floor, and deletion journal; cutover applies exactly those pinned expectations. Reads during simulated restore are checked against the action journal's restore state. Rollup membership/maturity and aggregation are independently calculated from the fixture contract and checked visible base rows. The runner checks the model after every action and once more after the drain.

| §6 invariant | Check |
| --- | --- |
| 1. Acknowledged logs | No duplicate logical identity or `rec_seq` at any readable checkpoint. Every visible row, including pre-finish rows, has the original identity, payload and pinned parse, and meets the logical expiry floor. After finish and restore all eligible committed rows must exist. At drain every input has settled and each acknowledged batch has a disposition, including required quarantines. |
| 2. Visible events | At most one visible row per logical record and `rec_seq`. Check all visible identities and original payloads, exact expected parser version **and generation**; committed expected rows cannot disappear. Pending rows cannot leak. |
| 3. Billing | Ledger matches bytes independently derived at the first eligible finish by segment, project, and batch. Skipped copies and records contribute zero. |
| 4. Watermark | Compare to independently derived monotone open-stream bounds, including restore floor. Unsettled landed or potentially landing inputs from the journal remain at or above the watermark even if model metadata drops them. |
| 5. Rollups | Independently determine eligible buckets (including dirty empty keys) and compare counts and log bytes or distinct actor sets to fresh aggregation of checked visible base rows. After drain every eligible bucket must be clean. |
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
| Independent rollup maturity | `independent-rollup-maturity-at-drain` exposes a deliberately delayed maturity predicate without using that predicate as its oracle. |

Each negative control changes one safeguard in a named schedule. The runner first requires the unmutated counterpart to pass, then requires an oracle violation of the expected invariant **and diagnostic prefix**; an assertion failure, accident or other diagnostic is not a passing control. The 16 recovered controls cover all six invariants. Seven added controls test omitted acknowledged input, wrong claim retention, ignored TTL, loss of pinned inputs after expiry, leaked pending generation rows, changed event payload, and delayed rollup maturity. See the exact case/defect mapping in `scenarios.py` and the recorded detections. The repository describes the three prior review rounds in aggregate; their transcripts, exact reproducers and corresponding fixes are unavailable here. These named schedules map to the published plan and modeled counterexamples, **not verified one-to-one reproductions of every review finding**. Controls mutate this Python model, not production patches; they demonstrate sensitivity to those particular injected defects, not general fault completeness.

## Coverage limits

Expiry/backfill now has randomized interleavings, but the random profiles still rely on named schedules for stale admission tickets across an epoch change, successor recovery while a predecessor insert is pending, snapshot publication during a unit, partial partition loss, and rollup installation after a concurrent invalidation. The scheduler groups inspection and submission and does not enumerate all legal interleavings. The oracle uses successful claim/finish/open/cutover receipts as linearization points, so it checks state safety and drain progress for these schedules, not all allowed/rejected actions or arbitrary liveness. It reads the simulated public base view and rollup store; it does not exercise real query/cache paths or prove actual parsing, tenant authorization, physical retention, or replica visibility. Rollup comparison permits dirty buckets until drain; the model uses a single abstract revision, one-minute fixture buckets and exact actor sets. Events have a fixture's original record payload and parser version/generation, not actual typed extracted fields. There is one template to correct and one abstract event per record.

The Mesh package states laws over the scalar transition decisions actually used by the simulator via `decisions.py` and tests their compiled equivalents against generated vectors. [Pending structural obligations](mesh/laws-pending/README.md) enumerate the stronger theorems over lists, sets, maps, identities and schedule history for I1–I6 under M17 #41. No proof verdict is available, and these scalar guards alone do not prove the global invariants.

## Assumptions and open gates

- A registered stream has an authoritative order and a nondecreasing flush clock. The model abstracts identical PUT retries into one logical request and models replay payload availability. The stream-fence gate exercises same-slot closure and in-place payload retirement on MinIO. Live R2 qualification remains open. [Stream-fence gate](../gates/stream-fence/README.md)
- Postgres transactions and ClickHouse partition writes are atomic steps. The model can fence insert admission by epoch, wait for admitted requests to settle, and inspect exact part membership on a target that sees every settled write. The ClickHouse writer fence remains open, including admission, drain after a lost response, and authoritative reads under replica lag and token eviction. The load simulation uses integer minutes, small chunks, and fixed segment-count grouping. Named fixtures exercise 20 daily partitions and 1,000 records. Wall-clock deadlines, throughput, watchdogs, backoff, and alert delivery belong to live tests.
- The model keeps durable batch owners after the hot index expires. The planned index needs sizing. A retry reuses its project's batch ID and the same records. One fixture template can be corrected, and each record maps to one event. Parsing, field type checks, version selection by release, byte calculation, poison isolation mechanics, and OTLP and SDK transports use fixture inputs or depend on later tasks.
- The model uses stable project and actor identities for deletion, with exact domain sets in place of HyperLogLog state. The read filter, deletion epoch in caches, field-value deletion, physical removal, and retention jobs need integration tests. The model permits physical purge after outstanding work drains and simulates log expiry separately. Recovery excludes rows deleted by the journal while it preserves the original ledger.
- Restore supplies an older ClickHouse image, current Postgres metadata and journal, and R2 segments from the replay cut. The scenario pins the janitor and assumes enough data to rebuild published generations. The model checks readiness under those inputs. Backup tooling, storage lifetimes, selective operator repair, and losses outside the replay horizon belong to the restore drill.
- §17's OpenRouter and native tree-sitter failures are separate from the loader state machine. Real-stack nightly replay and storage qualification are later tasks.
