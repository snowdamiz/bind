# Loader protocol simulator (T1.4.0)

**Gate OPEN — historical pass, R2-focused checks PASS, changed million-schedule and Mesh theorem qualification NOT RUN.** The task requires a million schedules with no invariant violation, proven applicable Mesh theorems, and regressions for the actual defects found in the three historical review rounds. Neither a sample nor the historical receipt alone qualifies the changed model.

[Model and replay instructions](../../evals/loader-protocol/README.md) · [R2 exact focused output and JSON receipts](../../evals/loader-protocol/evidence/r2-focused.txt) · [Earlier focused output (superseded)](../../evals/loader-protocol/evidence/recovery-focused.txt) · [Mesh package and law scope](../../evals/loader-protocol/mesh/README.md)

## Historical evidence (retained, not rerun at full scale)

Source: `git show 6459afa:evals/loader-protocol/README.md`, full commit `6459afa605a0cd822415079fd8a4e872e797e668`. The five model files (`README.md`, `model.py`, `oracle.py`, `scenarios.py`, `verify.py`) were recovered from that exact commit before changes. It incorporates the oracle fix to pin backfill input membership before any subsequent log expiry. The README reports:

- Python 3.14.8, **1,000,000 schedules**, seeds `[0, 1000000)`, **56,192,774 invariant checkpoints**, all passed. Its eight profiles omitted log expiry.
- **26 named schedules** passed; **16 negative controls** detected at expected invariants.
- `logs-expire-during-pending-backfill` failed I2 at cutover before the oracle correction (event `16777217`), and passed in 46 checkpoints with the correction.

The original README receipt is also retained in the recovered model README, labeled historical, and in the [verbatim receipt with source blob identities](../../evals/loader-protocol/evidence/historical-6459afa.txt). Its SHA-256 remains `fada7d841b5fb964e56a5994df85ba0340c60c09b69f42d5d56a6f44dde9b7f3`, identical to the blob in PR #13's reviewed commit. Before strengthening, the recovered five-file version locally passed the 26 named and 16 control cases on Python 3.13.16. There is no new million-schedule receipt for the expanded model.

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

## Focused evidence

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

Each campaign interval must include all nine profiles and every critical coverage condition, including every quarter-million CI shard. A failed coverage requirement produces a failure receipt and nonzero exit, regardless of invariant safety. The [R2 receipt](../../evals/loader-protocol/evidence/r2-focused.txt) contains every detection, boundary count and seed distribution and deterministic `RECEIPT ` JSON objects (schema version 1). Consolidate only successful runs for matching executed source hashes and the intended non-overlapping seed intervals; sum schedule counts, checkpoints, profiles, coverage, and per-boundary/fault counts, union actions, and retain the source/pin and exit evidence. A random campaign remains bounded by its profiles; real storage, cache paths, asynchronous generation write draining and several narrow races are not established by this simulation.

## Mesh D20 theorem obligations

[Package](../../evals/loader-protocol/mesh/) has `[verify] law_roots = ["laws"]`, 12 active Int/Bool transition laws and 12 compiled-regression test definitions (211 vectors) against the same decision functions executed in the Python model. The R2 change adds the monotonic/available snapshot-refresh decision and law and extends the rollup install decision, law and vectors to reject unresolved affected writes. The laws also concern actual stream closure, fencing, finish, first charge, watermark publication, generation membership and cutover, generation selection, TTL and deletion/restore visibility. They do not prove the entire simulator or the six global invariants. [Structural theorem specifications](../../evals/loader-protocol/mesh/laws-pending/README.md) retain the stronger obligations (including previous implicit claim pins, exact hidden chunk multiplicity under deletion and dirty-intent history) over identity sets, manifests, ledgers, stream history and rollup aggregation under [M17 #41](https://github.com/snowdamiz/bind/issues/41). None of the active laws is claimed unsupported, verified, or falsified without a real checker run.

**Not run:** `meshc test evals/loader-protocol/mesh`, `meshc verify . --json`, `--verdict --emit-proof`, and proof replay on the exact D19 toolchain. Here `command -v meshc` exited 1 and the Mesh submodule is uninitialized (status `-61f423a8a32eff8ab929df84c10411b17e5ff088 vendor/mesh`). The generic recursive Mesh test runner already discovers the package's tests; parent integration will consolidate candidate/trusted workflow and toolchain evidence. No workflow changes are part of this R2 work.

## Remaining integration needs

- Re-run the full expanded seed interval, not a historical campaign or the focused sample. R2 attempted `t3 fork-exec -- python3 -B evals/loader-protocol/verify.py --schedules 1000000 --start 0 --jobs 4`; exit 75: “No copy of this machine could start: t3_fork_run requires an E2B or Modal chat with a forkable disk. Namespace and AWS ECS Fargate chats do not support forks.” **No full schedules executed by this invocation; no local fallback.**
- Build/use the final recorded Mesh compiler and runtime; run the actual Mesh tests, active laws, verification/baseline preservation and nightly dual-checker verdict/proof replay. Record real checker reasons for any genuinely unsupported new law; route unresolved structural encoding and checker work through M17. Keep regressions.
- Preserve the historical receipt and task gate status when consolidating the changes; do not check off T1.4.0 on the basis of this focused result. Obtain the original three review transcripts/reproducers and map them to named regressions and removed fixes if available.
- Qualify closure and payload retirement on live R2, not only MinIO; qualify ClickHouse admission/drain, authoritative partition membership under lost responses/replica lag/token eviction, and pinned generations/ledger under actual restore. Prove or measure owner index retention and backup-chain source availability. Exercise actual read/cache deletion, TTL, dirty rollup invalidation and restore visibility with real storage, including the unresolved production rollup-retention contract in §6.
- Replay the simulator's schedules against the real loader on the `make dev` stack nightly (1,000 at a time per §17), with retained regression cases and exact gate evidence. Real latency/throughput, watchdog, alerting, release-aware parsing and transport faults have separate integration gates.
