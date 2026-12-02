# Loader protocol evaluation

This is the bounded executable model for T1.4.0, extended for the committed metadata rollback and retroactive PII restriction requirements. Its current focused checks pass. The full hosted campaign and real-loader/store qualification remain open. It uses Python 3.10 or later and the standard library. The schedule simulator runs without Mesh, R2, Postgres, or ClickHouse. A separate [Mesh transition theorem package](mesh/README.md) supplies active scalar laws and compiled regression test sources. The protocol is defined in [§6](../../docs/plan/06-ingest-storage.md). The backup assumptions come from [§15](../../docs/plan/15-reliability-operations.md), and the public failure cases come from [§17](../../docs/plan/17-testing-evaluation.md).

## Run and replay

Run these commands from the repository root.

```sh
python3 -B evals/loader-protocol/verify.py --named
python3 -B evals/loader-protocol/verify.py --controls
python3 -B evals/loader-protocol/verify.py --seed 17 --trace
python3 -B evals/loader-protocol/verify.py --schedules 2000 --start 0 --jobs 1
python3 -B -m unittest discover -s evals/loader-protocol -p test_aggregate_receipts.py -v
# Full gate on a suitably provisioned runner (use fork-exec on Acid cloud):
python3 -B evals/loader-protocol/verify.py --schedules 1000000 --start 0 --jobs 4
```

The campaign runs each integer seed in the interval once. A fresh model and random generator are created for each seed. Worker count does not affect which schedules run. The output gives the profile distribution, operations exercised, how many schedules injected each interruption at each loader boundary, and per-schedule counts of independently observed conditions (not just action calls). Each campaign interval must cover all 16 profiles and every condition in `verify.CRITICAL_COVERAGE` at least once, or it exits nonzero even if no invariant failed. This also applies to each quarter-million seed CI shard. Use `--seed N --trace` for a tiny smoke test or to replay a failure. Run one named case with `--named NAME --trace`.

For consolidation, each invocation emits a line prefixed `RECEIPT ` containing one JSON object, schema version 1, with the Python version and SHA-256 of each of the five executed simulator source files. Campaign receipts include `status`, half-open `start`/`stop`, counted `schedules` and `checkpoints`, `profiles`, `coverage`, `outcomes`, required/missing profiles and coverage, sorted `actions`, and `interruptions` (objects with `boundary`, `fault`, `schedules`). The `named`, `controls` and `seed` kinds include per-case results, detections with required diagnostics, or single-seed coverage respectively. Require a successful process exit, passing receipt, matching executed source hashes and the intended non-overlapping seed ranges before aggregating campaign counts. No PASS receipt is emitted on an invariant failure; a completed but coverage-insufficient campaign emits a fail receipt and exits nonzero. The Python hashes identify the working source, not a compiler or a proof verdict.

The [CI workflow](../../.github/workflows/loader-protocol.yml) qualifies the interval through four separate quarter-million seed jobs and a named/control job, followed by aggregation with `aggregate_receipts.py`. It requires all execution jobs to succeed and matching revision, pin, interpreter and simulator source fingerprints. The aggregator validates integer (not boolean or float) counts, per-shard checkpoint and coverage bounds, complete profile and blocked/drained outcome accounting, positive named checkpoints and exact expected control case/invariant/diagnostic prefix/checkpoint. The summary contains total schedules, checkpoints, coverage, profiles, shard boundaries and named/control totals; actions and interruption counts remain in the source receipts. Its unit tests mutate synthetic metadata, not actual execution receipts.

Profiles 0–8 vary input records, duplicate positions, landing and acknowledgement order, in-flight writes, lease turnover, token expiry, backfills, deletions, and restore timing. Within a load or replay, the scheduler can interrupt discovery, claim, read, batch selection, manifest preparation, submit, partition settlement, mark, and finish. Named schedules force narrower windows such as a pause after inspection and before submission. The campaign runs each schedule to its required drain or a verified unavailable checkpoint. It is bounded by the profiles and legal actions they expose.

Profile 0 now exercises late writes into mature buckets: a fresh packet attempts to install while a write is admitted, then the write settles (possibly after a lease change or retry); TTL can advance while the write is unresolved or while its row is visible but the unit remains unfinished after a rollup drain. Profile 5 attempts both stale and unpublished snapshot refreshes after an implicit claim pin. Profile 8 deliberately includes eligible source rows both before and after an expiry cutoff, other templates, edge records and multiple day chunks. It varies the generation start, version jumps, chunk order, fills/marks before and after TTL advance, a repeated lower TTL cut, live late arrivals, deletion, restore during a pending generation, retries, subsequent corrections and restore after publication. It also injects damaged hidden chunks, requires the mark to reject them, and refills with the pinned inputs. The oracle counts actual expired committed identities excluded before open, pinned identities expiring while pending (before the affected chunk's first fill on the current target, after its fill or after its mark), still-visible replacements published for expired inputs, and other exercised conditions. Expiry of one chunk cannot receive credit from an unrelated filled or marked chunk. The profile changes alter the resulting schedules; use each source revision to replay its own receipts.

Profiles 9–13 cover metadata rollback and privacy restrictions. Profile 9 chooses a prefix of the load transaction sequence and varies evidence availability, late PUT/write outcomes, and recovery. Profiles 10 and 11 select narrow metadata and privacy regressions. Profile 12 rolls back actual visibility transitions, including generation fill, mark, cutover, deletion, TTL, rollup install, restriction and restore. Profile 13 varies the order of pending generation work, TTL, deletion, old write admission and settlement, restriction, and restore. The oracle credits conditions observed in state and receipts. It distinguishes a blocked schedule from a drained schedule. Campaigns require both types.

Profile 14 selects the R4 synthetic storage regressions: misplaced and
duplicated base rows hidden by deletion, damage after mark, corruption
present before metadata rollback, corrupt backup prefixes, post-install
target damage, ordinary event expiry, and the single-organization cap
fixture. It adds nine required coverage conditions without removing the
previous 100. The sampler does not exhaust all storage interleavings.

Profile 15 independently randomizes freeze-time physical observations,
including no-op observations, faults before or during freeze, terminal
append outcomes, generation fill order, project-local cache invalidation,
metadata rollback versus restore, and deletion filters. It also selects
the named frozen-generation and slot-payload regressions. All 109 prior
coverage requirements remain with ten new requirements.

## Verification result

**R7 fresh implementation restart (2026-12-02):** 83 named schedules
(3,487 checkpoints), 86 exact negative controls (60 passing paired
baselines), and ten receipt tests pass. The exact R7 input
`6d9e1d32` reproduced both I1/I2 receipt aliasing and stale-epoch
admission without a duplicate. The [premise receipt](evidence/r7-premise.txt)
records the original failures. The new model separates proposal, physical
part exclusion, deterministic token, and unique admitted attempt ID.
Terminal outcomes bind to the original ID and exact ticket, including
during rollback and across target restore. The independent oracle derives
current lease epochs, admitted identities, terminal outcomes, and the
dedup window from the action history. It detects stale authority at the
event, not only at drain.

The [first focused run](evidence/r7-focused.txt) and
[Mesh receipt](evidence/r7-mesh.txt) qualify the original base at
`768c8edf`. After #66 advanced main to `57a29987`, the final
[focused run](evidence/r7-restack-focused.txt) passes two fresh 6,000-seed
intervals, `[36000, 42000)` (367,830 checkpoints) and `[42000, 48000)`
(367,014 checkpoints). Each covers all 16 profiles and 139 required
conditions. The [final Mesh receipt](evidence/r7-restack-mesh.txt) passes
359 vectors in 22 compiled tests, all 22 scalar laws, preservation of
the 21 prior requirements, and 22 independent project-bound proof
replays at pin `284e8485`. Profile 15 also samples the eight new
authority regressions, including deduplicated success, parallel parts,
duplicates before and after lease/target turnover, and rollback of an
image with an older outstanding attempt. All prior evidence is retained.
The [gate report](../../docs/gates/loader-protocol.md#r7-independent-review-failure-and-fresh-implementation-restart-2026-12-02)
records the two failed reviews, transition audit, exact base/pin, and
receipts. Fresh independent review, the hosted million-schedule campaign,
and real-store/loader qualification remain open.

**R6 correction (superseded) (2026-12-02):** 75 named schedules (3,195 checkpoints),
77 exact negative controls (54 passing paired baselines), ten receipt
tests, and two fresh adjacent 6,000-seed intervals
(`[12000, 18000)` and `[18000, 24000)`, 365,950 and 365,769 checkpoints)
passed. Both intervals independently cover all 16 profiles and 127
required conditions. The exact recorded Mesh artifact passes all 21
compiled scalar tests/laws, preservation of the 19 reviewed-head
requirements and 21 project-bound proof replays. See the
[R6 gate evidence](../../docs/gates/loader-protocol.md#r6-independent-review-failure-and-correction-2026-12-02)
and [focused receipt](evidence/r6-focused.txt). Full hosted qualification
and fresh independent review remain open.

R6 replaces full-ticket exclusion with unresolved physical-part authority
and binds cached results to the composite visibility and project-wide
dirty-range revision history. Profile 15 also varies same-epoch partial
observations, changed-subset repair probes, terminal outcomes, epoch
turnover and late closed-bucket cache invalidation. The independent
oracle rejects overlapping inspection/admission and checks every cache
hit against both its capture and the current expected visible event
multiset. A fresh base capture over a dirty range is allowed only after
affected writes settle; install and later invalidations do not revive
old captures. No change to the conservative privacy scope or store
qualification assumptions.

**Fresh R5 implementation restart (2026-12-02):** 73 named schedules
(3,069 checkpoints), 73 exact negative controls (52 passing paired
baselines), ten receipt tests, and two adjacent 6,000-seed intervals
(364,613 and 363,270 checkpoints) passed. Each sample independently
covered all 16 profiles and 119 required conditions. The exact recorded Mesh pin passed 345
vectors in 19 compiled tests and all 19 active laws, preserving all 17
prior requirements with 19 independently checked project-bound replays.
See the [premise test](evidence/r5-premise.txt), [focused receipt](evidence/r5-focused.txt),
[Mesh receipt](evidence/r5-mesh.txt), and [gate report](../../docs/gates/loader-protocol.md).
The hosted gate, independent review, and actual store/loader gates remain open.

**R4 focused result (superseded) (2026-12-02):** 65 named schedules (2,776 checkpoints),
67 exact negative controls (46 passing paired baselines), 10 receipt
tests, and 2,000 seeds (125,932 checkpoints) passed. All 15 profiles and
109 required conditions were observed. The recorded Mesh pin
`768c8edf54514d732982a986853ab7a8d55eeb86` passed 314 vectors in 17
compiled tests, 17 active laws, preservation of all 16 prior
requirements, and 17 independent native proof replays. See the
[R4 review, correction and qualification status](../../docs/gates/loader-protocol.md#r4-independent-review-failure-and-correction-2026-12-02)
and the [focused](evidence/r4-focused.txt) and [Mesh](evidence/r4-mesh.txt)
receipts. The hosted million-schedule run and actual store and loader
qualification remain mandatory; these receipts do not qualify them.


**Earlier current contract (2026-12-02; superseded by R4):** 56 named schedules, 55 controls, 10 receipt tests, 2,000 seeded schedules and 128,223 checkpoints pass locally. The sample covers all 14 profiles and 100 required conditions, with 1,468 drained, 286 metadata-blocked and 246 privacy-blocked schedules. All 16 active Mesh laws and compiled test definitions pass against the recorded pin, with 289 regression vectors and 16 project-bound second-checker proof replays. See the [fresh focused receipt](evidence/current-contract-focused.txt), [compiler receipt](evidence/current-contract-mesh.txt), and [gate report](../../docs/gates/loader-protocol.md). The current one-million schedule campaign remains pending.

**Historical receipt, not a result for this revision.** Recovered the five source files from `6459afa605a0cd822415079fd8a4e872e797e668` (incorporating the expiry oracle correction). Its README reports that on Python 3.14.8, all 1,000,000 schedules in `[0, 1000000)` passed with 56,192,774 invariant checkpoints. All 26 named schedules passed. Each of the 16 negative controls failed at its expected invariant. Before the oracle fix, `logs-expire-during-pending-backfill` failed I2 at cutover with event `16777217`. With the fix it passed in 46 checkpoints. The eight historical random profiles did not exercise log expiry. This [verbatim receipt with source blob identities](evidence/historical-6459afa.txt) is retained, not extrapolated to the changed simulator.

**Earlier recovery focused checks (2026-12-01, Python 3.13.16; superseded):** 27 named schedules passed; 23 single-defect negative controls failed with the intended invariant and diagnostic (16 distinct passing paired baseline schedules). 2,000 schedules in `[0, 2000)` passed with 136,598 invariant checkpoints. The fixture check validated 172 Mesh regression vectors. [Original focused output](evidence/recovery-focused.txt) is retained. Its source checkout recorded the uninitialized Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`; published PR #13 commit `46b4cc4` recorded `f8050490b4c5729505fa6028deaa2dd2607fb789`. Neither pin was compiled for this result.

**R2 focused checks (2026-12-01, Python 3.13.16; superseded):** all 31 named schedules passed; 28 negative controls detected their required invariant and diagnostic (19 distinct passing paired baselines). All 2,000 schedules in `[0, 2000)` passed with 144,662 invariant checkpoints and every critical condition covered. Independent replay of seed 74 no longer reports expiry-after-mark. The vector artifact check validates 211 regression vectors against the simulator decision functions, not compiled Mesh execution. See [R2 exact output and source-hashed receipts](evidence/r2-focused.txt) and the [gate report](../../docs/gates/loader-protocol.md). Both original P1 failures were reproduced on unmutated `46b4cc4` Python source; the updated regression cases and controls exercise their fixes.

**R3 focused checks (2026-12-01, Python 3.13.16):** 32 named schedules / 1,553 checkpoints, 30 negative controls at the exact required checkpoints (20 distinct passing paired baselines), and 9 receipt validation tests passed. All 2,000 seeds in `[0, 2000)` passed again with 144,662 checkpoints and every critical condition covered. The new R3 regression covers unexpected physical day chunks and damage after completion marks; both marks-only and set-based cutover mutants are detected. See [R3 exact focused output](evidence/r3-focused.txt). No scalar Mesh transition changes or new compiler verdicts are part of R3.

The expanded million-schedule campaign was attempted in R2 only via `t3 fork-exec`, which rejected the host (exit 75); no schedules ran in that invocation. R3 performed only the focused checks above. The later [corrected-head hosted receipts](evidence/hosted-46732978840/) aggregate to 1,000,000 schedules / 71,301,711 checks across all nine profiles and 21 critical coverage conditions. They are bound to the old merge checkout, not the restack. Restack [focused commands](evidence/restack-focused.txt) and [exact-pin Mesh tests, active laws, and proof replays](evidence/restack-mesh.txt) passed. Fresh hosted campaign and full law-gate qualification of the new revision remain required. See the [gate report](../../docs/gates/loader-protocol.md) for exact revision identities and open work.

## What the oracle checks

`model.py` defines storage and protocol transitions. `oracle.py` keeps its own action-input journal: PUT contents, clocks, landed/pending slots, discovery order and ordinal allocation, snapshot/retention pins (including previous implicit pins), first-copy selection, successful finishes, frontier, journal, logical TTL, submitted-but-unsettled write intents and published membership. Its expected source rows and ledger never use the model's manifests, generation chunks, owner index, visible data, tokens, clock or policy values. Claim, refresh and acknowledgement receipts are checked against that journal. When a generation opens, the oracle pins eligible committed `rec_seq` values and expected payloads by day using its own frontier, TTL floor, and deletion journal; successful fills and marks must match the exact expected hidden multiset under the current journal. Cutover requires all independently verified marks **and** an exact match of all physical chunks and row multiplicities for the generation against the mark-time expectations, before checking the public view. The journal hides newly deleted rows but physical purge is fenced while a generation is pending, so these marked rows remain in the physical expectation even if no longer visible. Restore target install clears the oracle's pending fill and mark evidence; new fills apply the current journal. Cutover applies exactly the pinned replacement expectations. Reads during simulated restore are checked against the action journal's restore state. Rollup membership/maturity and aggregation are independently calculated from the fixture contract and checked visible base rows. Write receipts must leave their affected buckets dirty until settlement, and TTL must invalidate previously checked visible keys even in an unfinished unit. The runner checks the model after every action and once more after the required drain or unavailable checkpoint.

For rollback, the oracle keeps its committed input journal outside the restored model image. It independently checks the older image's registry, order, ownership, pins, manifests, ledger, attempt state, journal and generation publications. Observed external effects must survive the metadata rollback. The oracle checks the absence of readable rows and cached results, and rejects authority operations, until the input evidence establishes the boundary and complete state. The model permits already-admitted external PUTs and writes to settle during the freeze. It accepts reopening only after terminal drain and exact reconciliation with independently supplied evidence. Physical evidence is retained across rollback and is not a snapshot of the observed target. A preexisting physical mismatch blocks recovery even after an unqualified edit.

For base writes, the oracle derives the full manifest from source actions,
pinned inputs, and the preparation journal. It compares full
partition-keyed row multisets at repair probes, mark, and finish, without
applying visibility filters. It tracks independent terminal effect and
cleanup evidence for all physical parts and generation chunks. The oracle
checks the retained backup prefix before filtering, and the complete
target at reopen and settled drain. Hidden and expired rows are included
until an explicit qualified disposition removes them.

Privacy edits advance the project's policy requirement and invalidate its result and rollup authority. Pending work keeps its original pins and manifests. The model restricts the whole project if no qualified repair or compliance evidence exists; current pins alone do not prove safety. The oracle keeps an independent restriction journal and checks policy pins, frozen membership, prepared manifests, late-write visibility, cached outputs, rollup invalidation, and attempted old-policy admission and correction/restore. Unknown source origin is excluded from ordinary correction membership.

| §6 invariant | Check |
| --- | --- |
| 1. Acknowledged logs | No duplicate logical identity or `rec_seq` at any readable checkpoint. Every visible row, including pre-finish rows, has the original identity, payload and pinned parse, and meets the logical expiry floor. Mark and finish require exact physical membership, including records hidden by the journal and rows in unexpected partitions. After finish and restore all eligible committed rows must exist. At drain every input has settled and each acknowledged batch has a disposition, including required quarantines. |
| 2. Visible events | At most one visible row per logical record and `rec_seq`. Check all visible identities and original payloads, exact expected parser version **and generation**; committed expected rows cannot disappear except for stated expiry or deletion. Base event placement, physical membership, and multiplicity are checked independently of visibility. No downgrade below a prior snapshot pin. Pending rows cannot leak, a hidden chunk cannot be marked complete with a missing, extra, misplaced, duplicate or otherwise different row, and no generation may publish if its entire physical target differs from the verified marks. |
| 3. Billing | Ledger matches bytes independently derived at the first eligible finish by segment, project, and batch. Skipped copies and records contribute zero. The synthetic single-organization cap bounds first-finish charges across projects and shards; replay and restore preserve them. |
| 4. Watermark | Compare to independently derived monotone open-stream bounds, including restore floor. Unsettled landed or potentially landing inputs from the journal remain at or above the watermark even if model metadata drops them. |
| 5. Rollups | Independently determine eligible buckets (including dirty empty keys) and compare counts and log bytes or distinct actor sets to fresh aggregation of checked visible base rows. Admission must record dirty intent, an unresolved write to a packet's bucket prevents installation, and logical expiry invalidates affected keys regardless of unit completion. After drain every eligible bucket must be clean. |
| 6. Deletion | A journal match is absent at every readable checkpoint, including late inserts, generation cutover, and reopen after restore. During restore the target serves no rows. |

Recovery qualification now belongs to a frozen interval and latches any
observed physical discrepancy until separately qualified remediation
(which is not modeled). Exact slot payload/retirement evidence derives
from admitted appends and disposition inputs rather than the namespace
observed at rollback. Subsequent exact equality or terminal outcomes
cannot remove observed uncertainty. The independent oracle compares
actual physical targets against its original effect history, including
observations within the freeze. It reconstructs retained event results
from original admitted effects, parser pins and published replacement
membership; it tracks publication/deletion invalidations and recovery
incarnations independently, probes cached reads at checkpoints, and
credits explicit observed read outcomes. The model rejects stale cache
authority even where the result's rows are unchanged. Current deletion,
expiry, privacy restrictions and unreadable targets still fence reads.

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
| R2 unfinished late-row expiry and rollup fence | `expiry-of-visible-unfinished-late-write` tests a fresh rebuild while admission is outstanding, a stale packet after settlement, and TTL after a clean rollup but before finish. |
| R2 monotonic pin | `snapshot-refresh-cannot-downgrade-an-implicit-pin` rejects the original [3, 1] pin sequence and unpublished refreshes, and permits valid equal/increasing refreshes. |
| R2 exact generation completion | `generation-mark-requires-exact-membership-and-multiplicity` rejects missing, duplicated, extra, misplaced and equal-count wrong membership/payload as well as a new journal match; verified repair permits publication. |
| R3 generation-wide physical target | `generation-cutover-requires-exact-physical-target` rejects an unexpected day holding a valid row, damage to a marked chunk, and extra journal-hidden copies. Repair permits publication, including a legitimate row hidden by a deletion after mark. |
| R2 affected-chunk coverage | `expiry-coverage-must-match-affected-day-chunk` marks a different day before expiry and requires no false coverage, then expires an actually marked day and requires coverage. |

Each negative control changes one safeguard in a named schedule. The runner first requires the unmutated counterpart to pass, then requires an oracle violation of the expected invariant, diagnostic prefix **and exact checkpoint**; an assertion failure, accident or other diagnostic is not a passing control. The 16 recovered controls cover all six invariants. Seven recovery controls test omitted acknowledged input, wrong claim retention, ignored TTL, loss of pinned inputs after expiry, leaked pending generation rows, changed event payload, and delayed rollup maturity. Five R2 controls test omitting dirty intent for mature writes, installing with an unresolved write, invalidating TTL only for finished units, accepting a snapshot downgrade, and accepting a hidden chunk with only subset membership. Two R3 controls replace generation-wide physical verification with marks only or set equality, respectively. The append-retry and expired-input-reselection controls now detect their incorrect hidden fills before cutover. See the exact case/defect/checkpoint mapping in `scenarios.py` and the recorded detections. The two new R2 P1 counterexamples and the R3 unexpected-day counterexample have regression cases; the repository describes the three original historical review rounds in aggregate, and their transcripts, exact reproducers and corresponding fixes are still unavailable here. These named schedules map to the published plan and modeled counterexamples, **not verified one-to-one reproductions of every historical review finding**. Controls mutate this Python model, not production patches; they demonstrate sensitivity to those particular injected defects, not general fault completeness.

## Coverage limits

Expiry/backfill, rollup install fencing and rejected snapshot refreshes now have randomized interleavings, but the random profiles still rely on named schedules for stale admission tickets across an epoch change, successor recovery while a predecessor insert is pending, snapshot publication during a unit, partial partition loss and the R3 unexpected-generation-day and post-mark corruption probes. The scheduler groups inspection and submission and does not enumerate all legal interleavings. Hidden fills settle atomically in the model; corruption injections probe exact membership, not the production asynchronous backfill admission/drain implementation. The oracle uses action receipts as linearization points, so it checks state safety and drain progress for these schedules, not all allowed/rejected actions or arbitrary liveness. It reads the simulated public base view and rollup store, probes hidden chunk contents at fill/mark and checks the full physical generation at cutover; it does not exercise real query/cache paths or prove actual parsing, tenant authorization, physical retention, or replica visibility. Rollup comparison permits dirty buckets until drain; the model uses a single abstract revision, one-minute fixture buckets and exact actor sets, with a per-packet affected-bucket write fence. Events have a fixture's original record payload and parser version/generation, not actual typed extracted fields. There is one template to correct and one abstract event per record.

The Mesh package states laws over the scalar transition decisions actually used by the simulator via `decisions.py` and tests their compiled equivalents against generated vectors. [Pending structural obligations](mesh/laws-pending/README.md) enumerate the stronger theorems over lists, sets, maps, identities and schedule history for I1–I6 under M17 #41. The final R7 exact-pin receipt covers all 22 scalar decision functions, including terminal receipt authority, and preserves all 21 R6 requirements. These guards alone do not prove the global invariants.

## Assumptions and open gates

- A registered stream has an authoritative order and a nondecreasing flush clock. The model abstracts identical PUT retries into one logical request and models replay payload availability. The stream-fence gate exercises same-slot closure and in-place payload retirement on MinIO. Live R2 qualification remains open. [Stream-fence gate](../gates/stream-fence/README.md)
- Postgres transactions and ClickHouse partition writes are atomic steps. The model can fence insert admission by epoch, wait for admitted requests to settle, and inspect exact part membership on a target that sees every settled write. The ClickHouse writer fence remains open, including admission, drain after a lost response, and authoritative reads under replica lag and token eviction. The load simulation uses integer minutes, small chunks, and fixed segment-count grouping. Named fixtures exercise 20 daily partitions and 1,000 records. Wall-clock deadlines, throughput, watchdogs, backoff, and alert delivery belong to live tests.
- The model keeps durable batch owners after the hot index expires. The planned index needs sizing. A retry reuses its project's batch ID and the same records. One fixture template can be corrected, and each record maps to one event. Parsing, field type checks, version selection by release, byte calculation, poison isolation mechanics, and OTLP and SDK transports use fixture inputs or depend on later tasks.
- The model uses stable project and actor identities for deletion, with exact domain sets in place of HyperLogLog state. The read filter, deletion epoch in caches, field-value deletion, physical removal, and retention jobs need integration tests. The model permits physical purge after outstanding work drains and simulates log and event expiry separately. Each logical TTL floor takes effect immediately, even on unfinished visible rows. Their physical membership stays intact for recovery and can be cleaned after finish. Recovery applies logical expiry and excludes journal matches from the visible target while preserving the original ledger. The equality contract concerns retained authoritative inputs; longer-retention rollup semantics remain an open §6 qualification.
- Postgres atomic commits are distinct from rollback of a valid older committed image. Fault fixtures explicitly supply or withhold the trusted position, complete metadata suffix and exact external reconciliation evidence. These inputs abstract a future qualified durability mechanism; copying a snapshot in the simulator is not an implementation of that mechanism. With missing evidence, the modeled service stays unavailable. ClickHouse restore relies on original manifest/source evidence and current policy. The model refuses installation when its required replay payload has retired. It does not decide whether other evidence could suffice in a qualified implementation.
- The cap fixture has one fixed organization and billing period, with a byte ceiling applied to eligible first-finish charges. It does not settle production allocation across organizations and periods, gateway enforcement, or metering reconciliation.
- The conservative PII scope is the affected project, not a founder-approved historical treatment. The fixture models policy-version pins, source origin, late writes, frozen membership, representative result/cache reads and replay guards. It never claims a historic payload is verified compliant. It does not implement redaction, field-level isolation, physical disposal, real exports or model inputs, an authorized repair protocol, or the real policy durability mechanism. Those qualify separately under §14, §17 and T10.7.
- §17's OpenRouter and native tree-sitter failures are separate from the loader state machine. Real-stack nightly replay and storage qualification are later tasks.
