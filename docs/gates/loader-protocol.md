# Loader protocol simulator (T1.4.0)

**Gate OPEN. R7 restart focused simulator and exact-pin Mesh checks pass after #66. A fresh independent review, hosted million-schedule campaign, full qualification, and real-loader/store gates remain open.**

[Model and replay instructions](../../evals/loader-protocol/README.md) · [R3 exact focused output and JSON receipts](../../evals/loader-protocol/evidence/r3-focused.txt) · [R2 focused output (superseded)](../../evals/loader-protocol/evidence/r2-focused.txt) · [Earlier focused output (superseded)](../../evals/loader-protocol/evidence/recovery-focused.txt) · [Mesh package and law scope](../../evals/loader-protocol/mesh/README.md)

## R7 independent review failure and fresh implementation restart (2026-12-02)

R6 failed PR #13 head `782875b91e643a1d5d6b48337bbb60ce13f710b3`.
R7 failed its correction, exact head
`6d9e1d32f0ae80910a0cde210c143b528c60b02a`. The fresh implementation
starts from that head, with both failed-review histories retained. It
merges exact main `7afa32d286d41b74163bf958d8f0d82883bd74e3` as
`4850537682b78096d0cf559d506221110ef48d44`, with recorded Mesh
`768c8edf54514d732982a986853ab7a8d55eeb86`. No review finding is a live
store observation.

The [unchanged R7 head reproduction](../../evals/loader-protocol/evidence/r7-premise.txt)
records both failures, using the reviewed Python source bytes.

- **P1 I1/I2:** for both base tables, a failed attempt and a later retry
  with the same epoch, target, unit, partition, and membership compared
  equal. A repeated terminal failure at checkpoint 15 removed the retry.
  A probe succeeded at 16, and the old oracle accepted drain at 30.
- **P2 I1:** the oracle had no independent current lease epoch.
  The retained `no-admission-fence` control admitted a stale epoch at
  checkpoint 12 and produced exactly one log row. The old oracle accepted
  drain at 24. A duplicate row is not a necessary consequence of a stale
  admission.

### Authority lifecycle

Four identities have different jobs:

| Identity | Role |
| --- | --- |
| `PhysicalPart` | Exclusive outstanding admission for one target incarnation, unit, table, chunk, and partition. |
| `WriteTicket` | Unadmitted proposal with lease epoch, target, part, and exact missing row payloads. Inspection grants no send authority. |
| `DedupToken` | Deterministic target/part/subset token. Different physical attempts can use the same token. The token window does not establish settlement. |
| `Attempt` and terminal outcome | Admission allocates a fresh durable monotone ID, commits dirty intent, and grants one modeled send. Terminal evidence must match the ID and the entire ticket of that outstanding attempt. |

A terminal failure removes only that attempt. A subsequent identical
retry gets a new ID. A duplicate, unknown, or mismatched receipt returns
an ignored outcome (`None`), not a terminal failure (`False`). Neither
the receipt nor token eviction can release the current part, change the
target, or change dirty intent. Matching success evidence may be
deduplicated without proving that a damaged row is present: marks and
finish still require exact physical membership.

The independent oracle constructs an `Admission` from its allocator
and the action input, not the model's lock map or receipt equality. It
retains all admitted IDs and terminal outcomes, derives a separate
token window, checks the exact physical delta at each terminal event,
and verifies ignored events change neither target nor metadata. It
rejects stale epoch, stale incarnation, unresolved predecessor, or
physical-part overlap at the admission or probe checkpoint. It also
independently checks the exact missing membership on accepted probes
and admissions.

| Transition class | Model and oracle history |
| --- | --- |
| Register, explicit lease loss, crash in preparation | Register initializes a shard epoch. Lease turnover increments only that shard. The oracle derives implicit preparation crashes from the selected source records and crash count. |
| Claim, read, select, prepare | Check the supplied lease where explicit. Claims without an epoch use the current lease. The metadata freeze rejects all authority operations. |
| Inspect, submit, mark, finish | Check the current lease, target/restore state, and predecessor drain. Inspect and submit exclude the same physical part even if membership differs. Verify exact membership before marks and finish; other same-epoch parts may be outstanding. |
| Terminal outcome, duplicate, token expiry/eviction | Match the outstanding attempt, not the current lease alone. An old-epoch predecessor can settle its own write. The token controls the physical effect of a valid success, never authorization to settle. |
| Metadata checkpoint, rollback, recovery | The image includes lease epochs, incarnation, allocator, and pending attempt records. Retained external authority and terminal history do not roll back. During freeze, settle only that retained authority; after exact suffix reconstruction reconcile original terminal outcomes, then increment leases before reopening. |
| Begin restore, install, replay, reopen | Begin restore increments all shard leases. Install requires drain and advances the target incarnation. Replays allocate new IDs. Old target proposals and terminal receipts cannot affect the replacement target, even after metadata rollback across the install. |
| Deletion, expiry, privacy, generations, rollups, janitor | Retain previous physical membership, cache, recovery uncertainty, and visibility obligations. Generation fills remain atomic synthetic transitions; real asynchronous backfill attempt drain is not qualified. |

This separates physical exclusion from terminal authority, including
during a rollback whose installed image contains an old attempt.
The allocator is in the durably recoverable metadata boundary; no
admission occurs in the uncertain interval. Recovery without the
required suffix remains unavailable. The model does not implement
the actual durable ID, reservation/send protocol, or a production
terminal-evidence source.

### Regression and focused qualification

All 75 R6 named schedules, 77 controls, 127 required conditions, and 21
compiled law requirements remain. New named cases cover both base tables,
the token window, parallel parts and independent shards, stale admission
with no duplicate, rollback of an older outstanding attempt, target
restore, and rollback across target installation.

| New control | Expected detection |
| --- | --- |
| `terminal-by-ticket` | I1 at 15, terminal receipt lacks exact outstanding attempt authority |
| `terminal-by-ticket-events` | I2 at 15, same diagnostic |
| `reuse-attempt-id` | I1 at 14, physical attempt identity reused or not freshly allocated |
| `terminal-by-id` | I1 at 19, mismatched exact ticket |
| `accept-duplicate-receipt` | I1 at 21, repeated terminal receipt |
| `no-admission-epoch-fence` | I1 at 12, stale epoch admitted without any existing write |
| `terminal-by-ticket-frozen` | I1 at 18, repeated receipt during freeze |
| `terminal-cross-incarnation` | I1 at 20, old target receipt |
| `ignore-dedup-token` | I1 at 17, terminal receipt produced different physical effects |

The retained `no-admission-fence` control now fails at admission
(checkpoint 24) instead of its later duplicate at 25. Two retained
controls also fail earlier at the independent membership check:
`expire-batch-owner` at 33 instead of 35, and `repin-on-replay` at 14
instead of 16. Their previous receipts are unchanged.

| Check | Result on 768c8edf before #66 |
| --- | --- |
| Named schedules | PASS 83, 3,487 checkpoints |
| Controls | PASS 86 exact detections, 60 passing paired baselines |
| Receipt tests | PASS 10 |
| Fresh `[24000, 30000)` | PASS 6,000 seeds, 363,594 checkpoints |
| Fresh `[30000, 36000)` | PASS 6,000 seeds, 364,450 checkpoints |
| Coverage | Each interval covers all 16 profiles and 139 conditions |
| Exact-pin Mesh | PASS 359 vectors, 22 compiled tests/laws, 21 reviewed-head requirements preserved, 22 independent project-bound replays |

See [R7 focused output](../../evals/loader-protocol/evidence/r7-focused.txt)
and [R7 exact-pin output](../../evals/loader-protocol/evidence/r7-mesh.txt).
The Mesh checks use the existing artifact at
`/tmp/bind-pin-768c8edf.t7HxLL` read-only. The first law submission omitted
its target import and received V0101; the corrected package passes.

### Final base and pin after #66

Main advanced during qualification through PR #66 to
`57a29987b7f7c0fbeffe8a441c89d424316bdf81`. Only the Mesh gitlink changed.
The nonforce merge checkout
`95bb55edf3139512ca4b6b031e6cfe0dfbf6cbe8` records pin
`284e8485a86bb2f172521bd54f7b6b5b37135090`; the simulator sources are
unchanged from `d241178`. The handoff resolves to
`/tmp/bind-pin-284e848.5hQW9U` (artifact 15578732981 from run 46828641198).
Both runs checked the artifact hashes and compiler identity, mounted the
artifact read-only, and performed no toolchain build.

| Check | Result on final base and recorded pin |
| --- | --- |
| Named schedules and controls | PASS 83 / 3,487 checkpoints; 86 exact controls / 60 baselines |
| Fresh `[36000, 42000)`, four workers | PASS 6,000; 367,830 checkpoints; 4,349 drained, 913 metadata-blocked, 738 privacy-blocked |
| Fresh `[42000, 48000)`, four workers | PASS 6,000; 367,014 checkpoints; 4,281 drained, 958 metadata-blocked, 761 privacy-blocked |
| Coverage | Both intervals independently exercise 16 profiles and 139 conditions |
| Receipt tests and vector artifact | PASS 10 tests, 359 vectors |
| Exact-pin Mesh | PASS 22 compiled tests, 22 laws, all 21 prior requirements preserved |
| Independent proofs | PASS 22 native second-checker verdicts and 22 project-bound replays |

See [final focused output](../../evals/loader-protocol/evidence/r7-restack-focused.txt)
and [final Mesh output](../../evals/loader-protocol/evidence/r7-restack-mesh.txt).
The final track-ownership check passes against the post-#66 base
(evaluation only, plus the neutral gate report). The R7 source and
report delta passes `git diff --check`. The full PR diff retains the
historical receipt's existing trailing blank line unchanged; the same
warning is present at the R7 reviewed input head.

The scalar `terminal_receipt_current` law checks exact ID and ticket
agreement. The [structural obligations](../../evals/loader-protocol/mesh/laws-pending/README.md)
still require a proof over action history and the allocator/recovery
state. The expanded one-million campaign, actual candidate/trusted law
gates, fresh independent review, real loader replays, and store gates
remain mandatory. No production qualification or task completion is
claimed.

## R6 independent review failure and correction (2026-12-02)

R6 failed exact PR #13 head
`782875b91e643a1d5d6b48337bbb60ce13f710b3`. PR #15 has landed; the
actual retargeted base is `main` at
`7afa32d286d41b74163bf958d8f0d82883bd74e3`.
Both recorded gitlinks are `768c8edf54514d732982a986853ab7a8d55eeb86`.
The following are synthetic protocol-model counterexamples, not live
storage observations.

- **P1 I2/I5:** a cached one-event result retained authorization through a
  late write into a previously clean, closed minute, the dirty interval,
  settlement and a rebuild to two events. The original oracle passed all
  64 review checkpoints. The R5 premise that publication/deletion/recovery
  tags and live row filters exhaust cache authority is false.
- **P1 I1:** an unsettled two-row ticket and a distinct one-row repair
  ticket for the same physical part and epoch could both be admitted.
  Explicit physical damage/partial observation is not terminal evidence.
  R6 observed the second successful admission at checkpoint 14, then
  duplicate logs at 15. Equality of the complete ticket is not an
  exclusive physical-part lock.

The [unmodified-head premise receipt](../../evals/loader-protocol/evidence/r6-premise.txt)
reproduces the stale one-row capture after a two-row rebuild and the
same-part overlap at checkpoints 14/15 without removing a safeguard.

The model now stores unresolved write authority in a map keyed by
`(target incarnation, unit, table, chunk, partition)`. Epoch and exact
missing membership belong to the attempt. A physical observation cannot
release that key. Inspection and admission independently require no
outstanding attempt for the part; admission still rechecks the original
probe, and successor work additionally requires shard-wide predecessor
drain. The terminal settlement path and qualified metadata suffix
reconciliation release the original attempt. Restore cannot install a new
target while writes remain unresolved. The oracle checks the independently
journaled outstanding attempts and actual target incarnation at each
qualified checkpoint, rejects both overlapping probes and admissions,
and separately rejects probes/admissions before predecessor drain.

The retained result authority is a composite of project-local publication,
deletion, ordinary dirty-range history and the non-rollback recovery
incarnation. Admission commits dirty intent before effects can escape;
ordinary admission, landed settlement, expiry and rollup installation
advance affected projects' range revisions even when the bucket was
already dirty. Publication, deletion and recovery commit their own
authority dimensions; a privacy restriction makes the project unavailable.
Hidden-generation fill/mark does not advance visible authority. The
representative whole-project event read may capture a fresh authoritative
base result when dirty but settled, never while that project has unresolved
writes. The result cannot be reused once any relevant authority changes,
even after a lost terminal write or after a successful rebuild. An
unrelated project remains readable. This is a conservative project-wide
range stamp, not a production query-specific cache key or a simulation of
an asynchronous cache publisher's read transaction.

The oracle independently invalidates captures from admitted membership and
terminal receipts, expiry against expected physical effects, installed
rollup keys, and the prior correction/deletion/recovery journal. Every
returned cache multiset must match both the capture and the **current**
expected visible event history. Explicit reads and capture attempts earn
coverage; implicit probes run at every readable checkpoint.

| Focused check | Result |
| --- | --- |
| Named schedules | PASS 75, 3,195 invariant checkpoints; all 73 prior cases retained |
| Negative controls | PASS 77, exact invariant/diagnostic/checkpoint, 54 passing paired baselines; all 73 prior controls retained |
| Fresh interval `[12000, 18000)`, one worker | PASS 6,000; 365,950 checkpoints; 4,270 drained, 1,004 metadata-blocked, 726 privacy-blocked |
| Fresh interval `[18000, 24000)`, one worker | PASS 6,000; 365,769 checkpoints; 4,215 drained, 1,049 metadata-blocked, 736 privacy-blocked |
| Coverage | Both intervals independently exercise all 16 profiles and all 127 critical conditions (119 retained, eight added) |
| Receipt tests | PASS 10 |
| Exact-pin Mesh | PASS 353 generated vectors, 21 compiled tests, 21 scalar laws, all 19 reviewed-head requirements preserved |
| Independent proof verdict and replay | PASS 21 native second-checker verdicts and 21 project-bound replays |

New named cases: `cache-late-closed-bucket-authority` (88 checkpoints,
including terminal failure, fresh capture, event settlement, rebuilt
count two, unrelated-project reuse, log and event expiry), and
`physical-part-authority-over-repair-subsets` (37 checkpoints,
including different-subset and exact-ticket rejection, takeover, token
eviction, terminal settlement and subsequently permitted exact repair).
The randomized profile 15 also varies the involved table, loss/settlement
ordering, epoch turnover and cache recapture. The synthetic partial row
is removed before the original terminal success, because that injected
observation alone is not trusted committed-effect evidence. A separately
injected missing row after terminal success exercises repair.

New exact controls: `reuse-cache-after-dirty-range` I2 at checkpoint 50
(terminal failure cannot revive obsolete authority),
`cache-capture-over-unresolved` I5 at 48,
`probe-unresolved-part` I1 at 13, and
`admit-unresolved-part` I1 at 14. The retained
`no-predecessor-drain` control now probes a *different* physical part
while the old epoch is unresolved; the independent oracle rejects that
probe at checkpoint 14 (I1) rather than waiting for a duplicate at 17.
This isolates shard-wide predecessor fencing from the new same-part
rule. No prior control was dropped.

[Focused execution and SHA-256 receipts](../../evals/loader-protocol/evidence/r6-focused.txt)
and [exact-pin toolchain and proofs](../../evals/loader-protocol/evidence/r6-mesh.txt).
The compiler artifact was verified and mounted read-only from
`/tmp/bind-pin-768c8edf.t7HxLL` in the retained Linux amd64 runner; no
toolchain was rebuilt and no live store was used. The actual base lacks
the theorem package; preservation is additionally against the 19
requirements inventoried from the previous reviewed head. The prior
R4/R5 recovery uncertainty latch, exact physical membership, original
slot-payload expectations, privacy, hard cap and restoration checks
remain active.

This model still assumes atomic admission/revision/visibility transitions
and positive terminal receipts; it does not qualify their implementation
or actual cache query-hash/filter/time/snapshot keys, read-publication
races, independently durable metadata, partial store outcomes or
authoritative replica reads. The two focused intervals are not the
hosted million-schedule campaign. Fresh independent review, full hosted
qualification, and the real-loader/store gates remain required.

## R5 independent review failure and fresh Sol restart (2026-12-02)

R5 failed exact head `0ac02d40054ce44c5600dbaf09c6342bb9c39d9b`
against `bind/local-development` (`0de35e146705b25090838a899eb476c088f0f109`).
R4's physical membership, preexisting corruption, expiry and hard-cap
checks passed. R5 independently found two P1 contract defects. Per the
two-failure rule, a fresh Sol implementation agent took over after R4 and
R5. Before editing the implementation it tested both failed premises on
the unmodified R5 head:

- Equality at the first and last observation of the frozen interval does
  not establish recovery qualification. A row disappeared and returned
  during the freeze; the original model reopened at checkpoint 25 and
  the independent oracle rejected it (I4).
- Filtering retained results against deletion and event expiry does not
  establish publication authority. A cached v1/g0 row survived v2/g1
  cutover and an older-backup restore, and the original oracle missed
  the stale cache. R5's original case passed 56 checkpoints; a separate
  minimal reproduction in this restart passed 46, returning the stale
  row at both reads.

[Unmodified-head premise receipt](../../evals/loader-protocol/evidence/r5-premise.txt).

The replacement domain model makes a frozen recovery interval the owner of
its evidence and an accumulating uncertainty state. Every modeled
physical observation during that interval compares the observed effects
with the retained original evidence, including before and after an
admitted terminal effect. Once a mismatch is observed, neither a matching
later physical image, a repeated recovery probe, nor settlement of a
previously admitted request can independently qualify the earlier
uncertainty. Only a separately qualified remedy could permit that; no
such remedy or new durability mechanism is represented. An exact
unchanged observation does not itself create uncertainty.

The R2 fixture now retains payload and retirement evidence from landed
appends and retirement dispositions, separate from the namespace it
observes. It compares exact slot keys, payloads, and retired markers.
The oracle derives the same obligations independently from its original
input and disposition journal. The named corrupted same-key payload case
demonstrates that a snapshot of the surviving namespace cannot qualify
it, even if the input later appears restored. This does not prove actual
R2 conditional PUT, listing completeness, durability, marker correctness,
or how to reconstruct missing original authority. Namespace/marker fault
injection beyond the modeled settlement and retirement cases, real
provenance and independent evidence retention, and separately qualified
remediation remain integration and structural obligations.

Cached event results now carry project publication and deletion revisions
plus a recovery incarnation that is not part of a rolled-back metadata
image. Cutover advances the project's publication revision in the same
transition as exact replacement membership; deletion advances the
project's deletion revision even when the filter matches no surviving
row. Successful metadata recovery and ClickHouse restore advance the
cache incarnation before readers resume. Cache use requires current
authority, a readable target, and current deletion, event expiry and
privacy restrictions. Pending generations cannot invalidate a still
current capture merely by filling or marking. An unrelated project's
publication does not invalidate a valid capture. There is no new
historical PII exemption or remedy.

The oracle reconstructs the captured multiset from independently
admitted event effects, original parser pins, and its exact published
replacement membership. It tracks invalidation history separately from
the model's cache tags, and independently probes the actual cached read
path at each checkpoint. Explicit cache-read actions earn coverage.
This catches both obsolete versions and otherwise identical results
whose publication, deletion or recovery authority has expired; a fresh
capture can read again. It does not qualify production cache placement,
atomic publication/snapshot fencing, or stored-result disposal.

| Focused check | Result |
| --- | --- |
| Named schedules | PASS 73; 3,069 invariant checkpoints (all 65 prior schedules retained) |
| Negative controls | PASS 73 at exact invariant, diagnostic and checkpoint (52 passing paired baselines; all 67 prior definitions retained) |
| Unbiased seeded sample `[0, 6000)`, two workers | PASS 6,000; 364,613 checkpoints |
| First sample outcomes | 4,222 drained, 1,058 metadata-blocked, 720 privacy-blocked |
| Independent adjacent sample `[6000, 12000)`, two workers | PASS 6,000; 363,270 checkpoints |
| Second sample outcomes | 4,202 drained, 1,058 metadata-blocked, 740 privacy-blocked |
| Sample coverage | Each interval independently covers all 16 profiles and 119 required conditions; all 109 prior conditions retained |
| Receipt mutation and accounting tests | PASS 10 |
| Vector consistency | PASS 345 vectors |
| Mesh package, pin `768c8edf54514d732982a986853ab7a8d55eeb86` | PASS 19 compiled tests and 19 active laws |
| Prior-law preservation and replay | All 17 prior requirements preserved; 19 independent native verdicts and project-bound replays PASS |

The initial consecutive 2,000-seed experiment completed its schedules
but failed its coverage gate for the preexisting rare
`metadata-rollback-after-lose_lease` condition. It was not counted as
qualification. Extend the same consecutive interval to 6,000 without
selecting or forcing seeds; all profiles and required conditions then
passed, including two schedules actually reaching that older condition.
The independent adjacent interval also passed every required condition.

| New named schedule | Checkpoints and outcome |
| --- | --- |
| `metadata-mismatch-during-freeze-is-monotone` | 30, metadata-blocked |
| `metadata-frozen-generation-mismatch` | 43, metadata-blocked after terminal late PUT |
| `metadata-exact-observation-is-not-damage` | 27, drained |
| `metadata-slot-payload-mismatch` | 29, metadata-blocked |
| `cache-publication-authority` | 50, drained |
| `cache-restore-incarnation` | 49, drained |
| `cache-metadata-incarnation` | 33, drained |
| `cache-deletion-epoch` | 32, drained |

| New single-defect control | Detection checkpoint | Invariant and diagnostic |
| --- | ---: | --- |
| `forget-frozen-mismatch` | 25 | I4 metadata reopened without complete recovery qualification |
| `snapshot-slot-recovery` | 24 | I4 metadata reopened without complete recovery qualification |
| `reuse-cache-after-publication` | 38 (cutover read probe) | I2 superseded cached event visible |
| `reuse-cache-after-restore` | 43 (reopen read probe) | I2 invalidated cached result authority reused |
| `reuse-cache-after-metadata-recovery` | 27 (recovery read probe) | I2 invalidated cached result authority reused |
| `reuse-cache-after-deletion` | 24 (deletion read probe) | I2 invalidated cached result authority reused |

Profile 15 varies the timing and kind of physical corruption and exact
observations, the partition, the admitted terminal PUT outcome, generation
fill order, recovery versus restore, and deletion filter. It also selects
the named frozen-generation and slot-payload cases. No prior profile,
critical coverage requirement, invariant, or negative control was removed.
Two scalar decisions for the recovery latch and cache authority add
31 compiled vectors. The inductive histories and collection/revision
bindings still require structural encoding under M17 #41; the scalar
proofs alone cannot prove those bindings.

[Focused source-hashed receipt](../../evals/loader-protocol/evidence/r5-focused.txt) ·
[Exact-pin Mesh preservation and proof replay](../../evals/loader-protocol/evidence/r5-mesh.txt).
All corrected-source checks were local, on the exact reviewed head plus
the working changes. The Mesh artifact was mounted read-only in an
existing offline Linux runner and checked by SHA-256 and compiler pin.
No duplicate compiler build, full local million run, live storage or
production operation was performed.

The canonical protocol plan from #55 remains unchanged. Fresh
independent review; the four current hosted seed shards and receipt
aggregation; full candidate/trusted law preservation and conformance;
and actual R2, metadata durability/fence, ClickHouse restore, privacy and
real-loader nightly replay remain required. The task and gate stay open.

## R4 independent review failure and correction (2026-12-02)

The independent Sol R4 review failed PR #13 at exact head
`68a72680cbfb1102f00ea6fdfdba79b871aa0964` and base
`bind/local-development` (`0de35e146705b25090838a899eb476c088f0f109`),
despite its 56 named schedules, 55 controls, 16 laws, and 2,000-seed
sample. It found two P1 defects:

- The base completion check scanned only partitions listed in the manifest.
  A journal-hidden row copied to an unexpected partition could earn a mark.
  A marked row moved to a different partition could still finish. The
  settled oracle compared visible identities, so both defects could pass drain.
- Metadata rollback took the observed external target as its own
  reconciliation evidence. An extra or misplaced row already present before
  rollback could survive recovery and reopen, even when the suffix fixture
  purported to supply complete metadata.

R4 scans the full unit membership when inspecting, marking, and finishing.
The multiset keys include the physical table, chunk, partition, unit, and
full row (including project, identity, generation, and payload). A probe
cannot admit repair for a misplaced or extra row. A mark requires the
correct multiset and terminal writes for its group. Finish checks the
whole unit again, even for previously marked groups. Journal visibility
does not remove rows from physical expectations. Only a modeled cleanup,
expiry, or qualified restore accounts for physical removal.

The model retains expected physical effects separately from target rows.
Admitted write outcomes, qualified removals, and pinned generation fills
advance those expectations. Metadata rollback does not replace them with
the observed target. A mismatch present at rollback freezes recovery even
if a later unqualified edit happens to make the rows agree. The oracle
derives its own manifest from source actions, original positions, and the
journal at prepare. It derives expected physical effects from authorized
terminal actions, cleanup, and frozen generation inputs. It checks exact
base probes, both physical targets at drain and reopen, and the physical
target before and after rollback. Restore verifies the retained backup
prefix before applying journal filters. It then checks the rebuilt
target before reopening. No qualified real durability mechanism is
assumed by these synthetic evidence fixtures.

The R4 review also left normal event expiry and hard-cap billing open.
The model now has independent logical log and event expiry floors. Event
expiry hides base and published replacement rows, invalidates affected
cached results and rollups (including visible unfinished writes), and
preserves unfinished physical membership until settlement. Rebuilds
exclude expired rows using the restore floors and frozen generation
inputs. The hard-cap fixture represents one organization and one fixed
billing period across projects and shards. It clamps otherwise eligible
first-finish bytes to the remaining cap, preserves charges through
rollback and restore, and does not reject accepted over-cap input from
storage. Production organization/period allocation, admission quota
enforcement, and billing reconciliation remain separate obligations.
No historical PII remedy or policy change is assumed.

| Focused check | Result |
| --- | --- |
| Named schedules | PASS 65, 2,776 invariant checkpoints |
| Negative controls | PASS 67 at exact invariant, diagnostic and checkpoint (46 passing paired baselines) |
| Seeded sample, `[0, 2000)`, one worker | PASS 2,000, 125,932 checkpoints |
| Sample outcomes | 1,472 drained, 305 metadata-blocked, 223 privacy-blocked |
| Sample coverage | All 15 profiles and 109 required conditions (all previous 100 retained) |
| Receipt checks | PASS 10 tests |
| Vector consistency | PASS 314 vectors |
| Mesh package, pin `768c8edf54514d732982a986853ab7a8d55eeb86` | PASS 17 compiled tests and 17 active laws |
| Preservation and proof replay | All 16 prior requirements preserved; all 17 independent native verdicts and project-bound replays PASS |

[Focused source-hashed receipts](../../evals/loader-protocol/evidence/r4-focused.txt) ·
[Exact-pin compiler and proof receipts](../../evals/loader-protocol/evidence/r4-mesh.txt).
These commands ran against the corrected working source over the reviewed
head, not against a later hosted checkout.

| R4 named schedule | Checkpoints and outcome |
| --- | --- |
| `base-mark-requires-exact-physical-membership` | 34, drained |
| `base-finish-rechecks-marked-physical-membership` | 28, drained |
| `metadata-preexisting-hidden-duplicate` | 30, metadata-blocked |
| `metadata-preexisting-hidden-move` | 34, metadata-blocked |
| `restore-rejects-corrupt-retained-prefix` | 34, drained after explicit fixture repair |
| `restore-reopen-requires-exact-target` | 32, drained after explicit fixture repair |
| `settled-physical-membership-includes-hidden-rows` | 26, drained |
| `ordinary-event-expiry-and-restore` | 104, drained |
| `organization-hard-cap-across-finish-and-replay` | 93, drained |

| R4 single-defect control | Detection checkpoint | Invariant and diagnostic |
| --- | ---: | --- |
| `enumerated-base-mark` | 18 | I1 base mark lacks exact physical membership |
| `set-base-mark` | 21 | I1 base mark lacks exact physical membership |
| `inspect-enumerated-part-only` | 21 | I2 base repair admitted with misplaced or extra physical rows |
| `marks-only-base-finish` | 22 | I2 base finish lacks exact physical membership |
| `snapshot-corrupt-recovery` | 25 | I4 metadata reopened without complete recovery qualification |
| `forget-preexisting-mismatch` | 29 | I4 metadata reopened without complete recovery qualification |
| `trust-corrupt-backup` | 26 | I1 restore installed corrupt retained base prefix |
| `unchecked-restore-reopen` | 27 | I2 base target lacks exact physical effects |
| `retain-hidden-purged-copy` | 26 | I1 base target lacks exact physical effects |
| `ignore-event-expiry` | 44 | I2 expired event visible |
| `expire-only-finished-events` | 97 | I5 rollup differs from base |
| `ignore-hard-cap` | 43 | I3 meter exceeds organization hard cap |

The original `any-row-is-part` and `keep-restore-marks` controls still
fail, now at mark checkpoint 16 and finish checkpoint 49 respectively,
before visible settlement or reopen. All other prior control checkpoints
and diagnostics remain unchanged. Profile 14 selects the R4 regressions;
the original 14 profiles remain required, along with nine new independent
coverage conditions. The existing hosted workflow must run all four
250,000-seed shards against the corrected head/base integration checkout.
The historical campaign does not qualify these sources. No duplicate
compiler build, local million-schedule run, live store, or real-loader
replay was attempted in R4.

The cap decision has a new active scalar law and 25 compiled regression
vectors. The multiset and transition-history obligations remain
structural [M17 #41](https://github.com/snowdamiz/bind/issues/41) work, not
claims of checker rejection or proof of the six global invariants.
Keep the exact R4 counterexamples and controls during encoding.
The canonical plan from #55 remains unchanged. T1.4.0 remains open pending
the fresh review, hosted qualification, actual metadata boundary, writer
fence, R2 and ClickHouse restore and nightly real-loader replay gates.

## Earlier current-contract model (2026-12-02; superseded by R4)

The evaluation extends PR #13 from exact head `f73f02c559d1e803ed3e7aadf8a871651d9830a0`. The canonical plan from #55 is unchanged. The prior million-schedule receipt covers different executable sources and cannot qualify this change.

| Current focused check | Result |
| --- | --- |
| Named schedules | PASS 56, 2,361 invariant checkpoints |
| Negative controls | PASS 55 at exact case, invariant, diagnostic and checkpoint (37 distinct passing paired baselines) |
| Seeded sample, `[0, 2000)`, one worker | PASS 2,000 schedules, 128,223 checkpoints |
| Sample outcomes | 1,468 drained, 286 metadata-blocked, 246 privacy-blocked |
| Sample coverage | All 14 profiles and 100 required conditions |
| Receipt checks | PASS 10 tests |
| Vector artifact check | PASS 289 vectors |
| Exact-pin Mesh package | PASS 16 compiled tests and 16 active laws |
| Local preservation and proof checks | 12 previous requirements preserved; all 16 native second-checker verdicts and project-bound proof replays PASS |

[Focused output and source identities](../../evals/loader-protocol/evidence/current-contract-focused.txt) · [Pinned compiler output and proof replays](../../evals/loader-protocol/evidence/current-contract-mesh.txt).

The model now rolls back a whole committed Postgres image independently of surviving R2 slots and retirement markers, ClickHouse rows, caches and unresolved external attempts. A transaction abort does not lose a committed suffix. The independent oracle keeps the original action journal across both failures and verifies that the older image actually lost the expected state. It checks the original stream floors, selected batch positions, ordinals, prepared manifests, attempts, ledger, journal, and published membership when qualified evidence permits recovery.

The recovery fixtures supply or withhold an independent commit boundary, the exact missing metadata and external-effect evidence. Reconciliation and terminal drain are required before any authority reopens. No real durability mechanism is selected by these inputs. Named cases include a registration that has never had a slot, a late PUT from a forgotten stream, a retired owner with no surviving payload or rows, admitted writes after promotion, a completed finish, lost deletion with no row reference, lost generation publication, stale rollup packets, and lost PII restrictions. The incomplete-image controls reject a consistent but older image, an unknown boundary, missing or mismatching external evidence, and recovery before terminal drain. Separate controls disable admission, finish, and reader or consumer fences.

The PII model pins policy versions and records whether source origin is known. Until an approved historical treatment and scope are qualified, it withholds the whole affected project. The restriction and rollup invalidation commit together. Existing admitted writes can settle late but cannot become visible. Preparation, new admission, old correction fill and cutover, and restore replay of unverified bytes cannot proceed. Ordinary frozen membership, original pins and historical charges stay intact. Expired source logs, edge and unknown-origin records, current but unverified policy pins, retained results, and missing required replay sources have named cases. The unsafe-replay controls reject both an inspection ticket and an attempted write carrying the exact old manifest on the new target. No repair is assumed.

Profiles 9 through 13 add random load-transaction rollback prefixes, named durability and privacy cases selected by seed, random visibility-transaction rollback prefixes, and interleaved PII restriction, source expiry, deletion, old admission and restore. Each hosted quarter-million seed shard must independently satisfy all coverage conditions and all profile requirements. The aggregator also requires blocked and drained outcome totals to match the observed conditions. A blocked schedule demonstrates safety, not settlement or no loss.

Qualification remains open until the fresh hosted run passes on the corrected sources and the full pinned toolchain gates pass. T1.4.0 also requires real-loader nightly replay of the schedules and qualification of the actual metadata durability boundary, R2, ClickHouse, and recovery paths. No live stores were used in this change. The original three review transcripts are still unavailable for a verified one-to-one mapping to their defects. Do not mark the task done or claim actual failover durability.

## Restack on main (2026-12-02)

PR #13's previous head was `d8e203b8c50eaeed6455dd7a544b5d240aec363b`, based on the now-merged `bind/mesh-law-gate` branch. The integration commit `51e0480709b8b3e5ae122c1d68f67963ed4d1caf` merges exact main `aab712f180573ddeb6b3069c210e7307252b2c0d` (including protocol-contract PR #55). The entire `docs/plan/` tree is identical to main; the old §6 edits are not carried forward. No executable simulator, oracle, control, vector, law, aggregator, or workflow source changed. The exact recorded Mesh pin remains `f8050490b4c5729505fa6028deaa2dd2607fb789`.

### Previous corrected-head campaign

[Hosted run 46732978840](https://github.com/snowdamiz/bind/actions/runs/46732978840) reported success for all four quarter-million seed jobs and the named/control job. Their receipts identify the actual checkout `c8efd43ad6fbca958882d6c89a4293e1dd98083c`, the merge of the previous base `9f051c7f3f0c0e2a1e34d6203831ec7ba1d1a533` and head `d8e203b8c50eaeed6455dd7a544b5d240aec363b`. The aggregate job did not complete qualification due to the pre-public GitHub Actions billing failure.

We downloaded the five unchanged [execution receipts](../../evals/loader-protocol/evidence/hosted-46732978840/) and fetched the exact checkout. Its executable evaluation and workflow tree matched the integrated tree before evidence-only changes. The unchanged aggregator, invoked against the recorded merge SHA, pin, and exact source hashes, produced the [aggregate JSON](../../evals/loader-protocol/evidence/hosted-46732978840/aggregate.json):

| Result | Value |
| --- | ---: |
| Non-overlapping schedules | 1,000,000 |
| Invariant checkpoints | 71,301,711 |
| Random profiles covered | 9 |
| Critical coverage conditions met in every shard | 21 |
| Named schedules | 32 |
| Negative controls | 30 |

This is evidence for the same executable sources, **not** a hosted run of the retargeted PR. The CI aggregator must still require the new checkout's exact identity and all of its execution jobs. No local million-schedule rerun was necessary for this comparison.

### Restack checks

The [focused receipt](../../evals/loader-protocol/evidence/restack-focused.txt) records the integration checkout and actual executed Python source hashes.

| Check | Result |
| --- | --- |
| Named schedules | PASS 32; 1,553 checkpoints |
| Controls | PASS 30; 20 distinct passing paired baselines |
| Receipt mutation tests | PASS 9 |
| Generated vector consistency | PASS 211 vectors |
| Exact-pin `meshc test .` (loader package) | PASS 12 compiled tests |
| Exact-pin `meshc verify . --json` (loader package) | PASS all 12 active laws |
| Exact-pin `meshc verify . --verdict --emit-proof /proofs --json` | PASS all 12, native second checker |
| Exact-pin project-bound `meshc replay <artifact> --project . --verdict --json` | PASS 12 artifacts, matched project and independent verdict |

The [Mesh receipt](../../evals/loader-protocol/evidence/restack-mesh.txt) records the compiler and runtime archive checksums, package tree, inventory, native verdicts, compiled tests, and proof replays. The compiler and runtime came from an existing exact-pin Linux x86-64 artifact mounted read-only. The package ran in a private Ubuntu 24.04 scratch container, without rebuilding the compiler. The restack adds a new law package and changes no existing base policy or trusted gate file. Full repository-wide hosted law preservation and conformance checks remain required; the focused commands do not replace them.

### Contract gaps at that restack (historical)

The restacked simulator assumed current Postgres metadata and a current deletion journal. It lacked committed metadata rollback, the trusted completeness boundary, and PII-policy restrictions on replay. The current-contract change above addresses these modeled cases. The previous campaign and 12 scalar laws remain evidence only for that older model.

## Historical evidence (retained, not rerun at full scale)

Source: `git show 6459afa:evals/loader-protocol/README.md`, full commit `6459afa605a0cd822415079fd8a4e872e797e668`. The five model files (`README.md`, `model.py`, `oracle.py`, `scenarios.py`, `verify.py`) were recovered from that exact commit before changes. It incorporates the oracle fix to pin backfill input membership before any subsequent log expiry. The README reports:

- Python 3.14.8, **1,000,000 schedules**, seeds `[0, 1000000)`, **56,192,774 invariant checkpoints**, all passed. Its eight profiles omitted log expiry.
- **26 named schedules** passed; **16 negative controls** detected at expected invariants.
- `logs-expire-during-pending-backfill` failed I2 at cutover before the oracle correction (event `16777217`), and passed in 46 checkpoints with the correction.

The original README receipt is also retained in the recovered model README, labeled historical, and in the [verbatim receipt with source blob identities](../../evals/loader-protocol/evidence/historical-6459afa.txt). Its SHA-256 remains `fada7d841b5fb964e56a5994df85ba0340c60c09b69f42d5d56a6f44dde9b7f3`, identical to the blob in PR #13's reviewed commit. Before strengthening, the recovered five-file version locally passed the 26 named and 16 control cases on Python 3.13.16. This historical receipt is separate from the later corrected-head hosted receipts above.

## Source and previous focused evidence

The earlier [recovery-focused receipt](../../evals/loader-protocol/evidence/recovery-focused.txt) is preserved unchanged: 27 named schedules, 23 controls (16 passing paired baselines), 2,000 seeds / 136,598 checkpoints, 172 generated vectors checked. This is not the R2 result. Its source checkout recorded the uninitialized submodule pin `61f423a8a32eff8ab929df84c10411b17e5ff088`; PR #13's published reviewed commit `46b4cc49e7cdb9ddb7d7a52c3f878c407475d35a` instead records `f8050490b4c5729505fa6028deaa2dd2607fb789`. Neither was compiled for that focused result. Its expiry-after-mark count (87) had a coverage defect: another chunk's mark could be credited.

The R2-focused Python commands below ran on the **modified working source**, with checkout HEAD `cb8a5432503a5bc86d33648f74f2c75d41a70872` and uninitialized local gitlink `61f423a8a32eff8ab929df84c10411b17e5ff088`, not a checkout/compiled run of the published PR pin. Each machine-readable receipt hashes the executed Python sources (`decisions.py`, `model.py`, `oracle.py`, `scenarios.py`, `verify.py`) independently of HEAD. The actual published base and local gitlink are recorded in the output. The new source must still be qualified on the final recorded D19 compiler.

## Independent R2 review findings and corrections (2026-12-01)

The independent review of `46b4cc4` supplied two defects in the unmutated model, one incomplete generation guard and one coverage false positive. Executing the original four Python modules directly from `git show 46b4cc4` reproduced:

- **I5:** register stream a, land/load an initial record, land a late record at `t=now-10`, prepare and write the first (logs) part without finishing the unit, drain rollups, then `expire_logs(t+1)`. At checkpoint 34: `I5 rollup differs from base ('logs', 1, 1, 143990)`. The visibility floor previously invalidated physical expiry only for finished units.
- **I2:** after an implicit claim of snapshot 3, refreshing to 1 succeeded; the next unit pinned 1, producing `[3, 1]`.
- **I2:** after duplicating the stored rows of a filled hidden chunk (fault injection), the original subset check accepted its completion mark at checkpoint 33, before cutover.
- **Coverage:** seed 74, profile 8, credited expiry-after-mark even though day 100 was marked and the expired pinned records belonged to day 99.

Changes align the model with current §6 without altering the protocol text. Every admitted base write now records its dirty intent atomically with admission; a fresh rollup packet cannot install while an affecting write is unresolved, and settlement invalidates a pre-settlement packet when the base changes. The TTL floor and dirty invalidations change together for all newly hidden rows, including visible rows of unfinished units. Physical part membership is preserved for unfinished recovery probes; logical TTL applies before completion and across restore. Equality is over the fixture's retained authoritative inputs, not a decision about longer-retention rollup semantics. A refresh must be at least the last fetched **and** last claimed snapshot on the shard and no greater than the published version. Prior unit pins remain immutable. Hidden generation retries are atomic in this model; a mark requires equality of the expected and stored row multisets for that day under the current journal, not just inclusion. Extra, missing, duplicated, misplaced or payload-different rows cannot earn a mark. A journal change between fill and mark requires repair if the stored chunk no longer meets the expectation.

The oracle uses its own action-input/receipt journal for snapshot bounds, admitted-write bucket intents, pinned day membership/payloads, expiry and completion evidence. It requires intent before settlement, rejects a successful overlapping install even if aggregations coincidentally agree, checks TTL invalidations against the last independently validated visible rows, and checks exact hidden multisets on successful fills and marks before cutover. It derives expiry coverage from the affected pinned identities' own day chunks, resetting fill/mark evidence when a restore target is installed. A fresh-read install attempt is counted as fenced only if no action intervened before the rejected publication. Profiles 0, 5 and 8 now exercise the late-row/rollup race, invalid snapshot refreshes and corrupted hidden-chunk probes respectively.

| R2 regression | Passing checkpoints |
| --- | ---: |
| `expiry-of-visible-unfinished-late-write` | 48 |
| `snapshot-refresh-cannot-downgrade-an-implicit-pin` | 58 |
| `generation-mark-requires-exact-membership-and-multiplicity` | 67 |
| `expiry-coverage-must-match-affected-day-chunk` | 46 |

| R2 negative control | Detected at checkpoint | Required diagnostic |
| --- | ---: | --- |
| `expire-only-finished` | 37 | I5 rollup differs from base |
| `late-dirty-intent` | 30 | I5 admitted write lacks dirty intent |
| `install-with-unsettled-write` | 32 | I5 rollup installed with unresolved write |
| `downgrade-snapshot-pin` | 22 | I2 invalid snapshot refresh receipt |
| `subset-generation-mark` | 42 | I2 generation mark lacks exact pinned membership |

The existing append-on-retry and reselect-after-expiry controls now fail earlier at the independently verified hidden fill (I2, checkpoints 64 and 39 respectively), rather than at cutover. The original expiry regression still passes in 46 checkpoints. The two P1 findings from R2 are reproduced; the exact transcripts of the three historical review rounds still need to be recovered before claiming one-to-one reproduction of each original defect. Controls mutate the model, not live production code.

## R2 focused evidence (retained)

| Invocation | Measured result (Python 3.13.16) |
| --- | --- |
| `python3 -B evals/loader-protocol/verify.py --named` | PASS 31 named, 1,499 invariant checkpoints |
| `python3 -B evals/loader-protocol/verify.py --controls` | PASS 28 negative controls, each matching invariant **and diagnostic**, 19 distinct passing unmutated baselines |
| `python3 -B evals/loader-protocol/verify.py --schedules 2000 --start 0 --jobs 4` | PASS all 2,000 seeds, **144,662** invariant checkpoints, all critical coverage |
| `--schedules 256` with `--jobs 1` and `--jobs 4` | Both exited 0; identical complete stdout including JSON receipt and counts (18,731 checkpoints) |
| `--seed 74` | PASS profile 8, 145 checkpoints; before-fill coverage present, after-mark absent |
| `--schedules 1` | Expected failure exit 1: coverage/profile gate rejects inadequate interval; fail receipt |
| `python3 -B evals/loader-protocol/mesh_vectors.py --check` | PASS 211 generated regression vectors current with Python decision functions (artifact check only) |

Sample profile counts (0–8): 233, 227, 214, 222, 209, 220, 207, 242, 226. A condition counts each schedule at most once; conditions intentionally overlap (including both before-fill and after-fill on different affected chunks). All 21 critical coverage conditions were independently observed:

| Condition | Schedules |
| --- | ---: |
| Actual committed log expiry | 328 |
| Source expired before generation opens | 226 |
| Pinned source expires while pending | 226 |
| Pinned expiry before affected chunk's first fill on current target | 124 |
| Pinned expiry after affected chunk's fill | 102 |
| Pinned expiry after affected chunk's mark | 50 |
| Expired pinned input published, not deleted | 224 |
| Nonempty generation | 661 |
| Live finish while generation pending | 226 |
| Pinned generation input deleted | 51 |
| Chunk refilled | 438 |
| Restore with pending generation | 123 |
| Successive correction of the same identity | 119 |
| Mature-bucket write admitted | 479 |
| Fresh rollup packet fenced by unsettled write | 233 |
| Visible unfinished log expires | 163 |
| Visible unfinished log expires after an independently checked clean mature rollup | 163 |
| Snapshot downgrade rejected | 220 |
| Snapshot downgrade after implicit pin rejected | 220 |
| Unpublished snapshot rejected | 220 |
| Invalid hidden-generation membership rejected | 170 |

Each campaign interval must include all nine profiles and every critical coverage condition, including every quarter-million CI shard. A failed coverage requirement produces a failure receipt and nonzero exit, regardless of invariant safety. The [R2 receipt](../../evals/loader-protocol/evidence/r2-focused.txt) contains every detection, boundary count and seed distribution and deterministic `RECEIPT ` JSON objects (schema version 1). A random campaign remains bounded by its profiles; real storage, cache paths, asynchronous generation write draining and several narrow races are not established by this simulation.

## R3 review findings and corrections (2026-12-01)

The independent review of PR #13 at `f4db51c` reported a generation-wide I2 counterexample: copying a valid hidden day-100 row into unexpected day 101 could not earn a mark for day 101, yet publication succeeded using only day 100's mark. The old visibility projection iterated only planned days, so the unexpected physical copy was also absent from the oracle's visible-row checks.

The new named case recreates this arrangement. In addition to the per-day mark check, cutover now compares the entire physical target for that generation, including **all** stored day keys and exact payload multisets, with the expected rows verified at each mark. A mark records the exact pinned rows adjusted for the journal at mark time. A later journal deletion hides matching rows immediately but cannot physically purge pending generations; the legitimately retained marked row therefore remains part of the physical expectation until publication, and an extra copy of it still fails the check. Restore resets both pending marks and their physical evidence. Publication's simulated base read scans all stored chunks of published generations rather than enumerating only planned days. Independently, the oracle records the mark-time expectations from its own pinned input and journal history, then checks physical day and row multiplicity at a successful cutover **before** consulting the visible projection. It does not trust the model's mark data or filter out journal-hidden rows in this probe.

| R3 regression/control | Result |
| --- | --- |
| `generation-cutover-requires-exact-physical-target` | PASS 54 checkpoints: rejects an unexpected chunk, duplicate/omitted/changed rows after mark, and an unexpected copy of a journal-hidden row; exact repaired target publishes; deletion and purge still work. |
| `marks-only-generation-cutover` | DETECTED at checkpoint 36, I2 `generation cutover lacks exact physical target membership` |
| `set-generation-cutover` | DETECTED at checkpoint 39, same I2 diagnostic (set equality loses multiplicity) |

Receipt aggregation now rejects impossible accounting even when all four shards have nominal PASS receipts and their arithmetic totals agree. All numeric counts must be integers, not booleans or integral floats; each shard needs at least one checkpoint per schedule, profile counts must be positive and bounded and sum exactly to its interval size, and all coverage counts must be within `[0, schedules]` with positive critical coverage. Interruption counts, when supplied, are likewise bounded. Every named schedule must have a positive integer checkpoint count agreeing with the named total. Control detections must match the defined case, actual and expected invariant, expected diagnostic prefix, matching actual diagnostic, and exact detection checkpoint, with all paired baselines present. The control runner now also requires that checkpoint. Synthetic receipt mutation tests cover these rejection paths, including bool/float aliases and undercounts or invalid per-item values concealed by a correct total; their fixtures are not million-schedule evidence.

### R3 focused evidence

All commands below exited 0 on Python 3.13.16, executing the modified working sources, not a Git checkout/compiled run of the published revision. [Exact R3 output](../../evals/loader-protocol/evidence/r3-focused.txt) retains every detection, sample coverage count and source-hashed JSON receipt, plus the aggregator and test source hashes.

| Invocation | Measured result |
| --- | --- |
| `python3 -B evals/loader-protocol/verify.py --named` | PASS 32 named schedules, 1,553 checkpoints |
| `python3 -B evals/loader-protocol/verify.py --controls` | PASS 30 negative controls at exact required checkpoints, invariants and diagnostic prefixes; 20 distinct passing paired baselines |
| `python3 -B -m unittest discover -s evals/loader-protocol -p test_aggregate_receipts.py -v` | PASS 9 tests with explicit metadata mutations |
| `python3 -B evals/loader-protocol/verify.py --schedules 2000 --start 0 --jobs 4` | PASS 2,000 seeds, 144,662 checkpoints, all nine profiles and all 21 critical coverage conditions; counts match the R2 sample above |

The two new controls and named case specifically cover the R3 finding. The existing write, expiry, deletion and restore regressions still pass. The random schedule profiles were not expanded in R3. No full campaign, Mesh build, compiler verification or proof replay was run in this round. Previous receipt files are unchanged.

### CI qualification workflow

The [loader-protocol workflow](../../.github/workflows/loader-protocol.yml) runs the named and controls lane (and generated-vector consistency check) and four independent 250,000-seed campaign jobs starting at 0, 250,000, 500,000 and 750,000. The aggregate job requires the named/control and campaign jobs to succeed, downloads their artifacts, runs the receipt mutation tests, and invokes [`aggregate_receipts.py`](../../evals/loader-protocol/aggregate_receipts.py). It requires matching Bind commit, Mesh gitlink, Python version and executed-source fingerprints, exact non-overlapping intervals, receipt completeness and accounting. Its `loader-qualification-summary` artifact sums schedules, checkpoints, profiles and coverage, retaining the per-shard ranges/checkpoints and named/control totals. Actions and boundary/fault observations stay in the individual receipts. The R3 focused output is deliberately **not** an input to that CI aggregation. Qualification still requires a real successful run of the full workflow on the final revision and separate Mesh theorem evidence.

## Mesh D20 theorem obligations

[Package](../../evals/loader-protocol/mesh/) has `[verify] law_roots = ["laws"]`, 12 active Int/Bool transition laws and 12 compiled-regression test definitions (211 vectors) against the same decision functions executed in the Python model. The R2 change adds the monotonic/available snapshot-refresh decision and law and extends the rollup install decision, law and vectors to reject unresolved affected writes. The laws also concern actual stream closure, fencing, finish, first charge, watermark publication, generation membership and cutover, generation selection, TTL and deletion/restore visibility. They do not prove the entire simulator or the six global invariants. R3 leaves the scalar decision functions unchanged and extends the [structural theorem specifications](../../evals/loader-protocol/mesh/laws-pending/README.md) so that publication requires exact generation-wide physical membership, including rows verified before a later deletion, not just marks. These specifications retain the stronger obligations over identity sets, manifests, ledgers, stream history and rollup aggregation under [M17 #41](https://github.com/snowdamiz/bind/issues/41). At this R3 stage, the active laws had not yet been run against the exact-pin compiler; see the restack results above.

**Not run in R3:** `meshc test evals/loader-protocol/mesh`, `meshc verify . --json`, `--verdict --emit-proof`, and proof replay on the exact D19 toolchain. In R2, `command -v meshc` exited 1 and the Mesh submodule was uninitialized (status `-61f423a8a32eff8ab929df84c10411b17e5ff088 vendor/mesh`). The generic recursive Mesh test runner already discovers the package's tests; candidate/trusted workflow and toolchain evidence still need qualification. No workflow files were changed in the focused R3 work.

## Remaining integration needs

- Qualify the fresh full seed interval using the existing CI workflow and new aggregate receipt, not the historical campaigns or the focused sample. Historically, R2 attempted `t3 fork-exec -- python3 -B evals/loader-protocol/verify.py --schedules 1000000 --start 0 --jobs 4`; exit 75: “No copy of this machine could start: t3_fork_run requires an E2B or Modal chat with a forkable disk. Namespace and AWS ECS Fargate chats do not support forks.” **No full schedules executed by this invocation; no local fallback.** R3 did not attempt another full campaign.
- Run the full candidate/trusted hosted toolchain, law preservation and conformance checks on the final revision. The focused package tests, active laws, and dual-checker proof replay passed during the restack. Record real checker reasons for any genuinely unsupported new law; route unresolved structural encoding and checker work through M17. Keep regressions.
- Preserve the historical receipt and task gate status when consolidating the changes; do not check off T1.4.0 on the basis of this focused result. Obtain the original three review transcripts/reproducers and map them to named regressions and removed fixes if available.
- Qualify closure and payload retirement on live R2, not only MinIO; qualify ClickHouse admission/drain, authoritative partition membership under lost responses/replica lag/token eviction, and pinned generations/ledger under actual restore. Prove or measure owner index retention and backup-chain source availability. Exercise actual read/cache deletion, TTL, dirty rollup invalidation and restore visibility with real storage, including the unresolved production rollup-retention contract in §6.
- Replay the simulator's schedules against the real loader on the `make dev` stack nightly (1,000 at a time per §17), with retained regression cases and exact gate evidence. Real latency/throughput, watchdog, alerting, release-aware parsing and transport faults have separate integration gates.
