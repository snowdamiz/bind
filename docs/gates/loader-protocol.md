# Loader protocol simulator (T1.4.0)

**Gate OPEN — historical pass, recovery focused checks PASS, expanded million-schedule and Mesh theorem qualification NOT RUN.** The task requires a million schedules with no invariant violation, proven applicable Mesh theorems, and regressions for the actual defects found in the three review rounds. Neither a sample nor the historical receipt alone qualifies the changed model.

[Model and replay instructions](../../evals/loader-protocol/README.md) · [Full focused command output](../../evals/loader-protocol/evidence/recovery-focused.txt) · [Mesh package and law scope](../../evals/loader-protocol/mesh/README.md)

## Historical evidence (retained, not rerun at full scale)

Source: `git show 6459afa:evals/loader-protocol/README.md`, full commit `6459afa605a0cd822415079fd8a4e872e797e668`. The five model files (`README.md`, `model.py`, `oracle.py`, `scenarios.py`, `verify.py`) were recovered from that exact commit before changes. It incorporates the oracle fix to pin backfill input membership before any subsequent log expiry. The README reports:

- Python 3.14.8, **1,000,000 schedules**, seeds `[0, 1000000)`, **56,192,774 invariant checkpoints**, all passed. Its eight profiles omitted log expiry.
- **26 named schedules** passed; **16 negative controls** detected at expected invariants.
- `logs-expire-during-pending-backfill` failed I2 at cutover before the oracle correction (event `16777217`), and passed in 46 checkpoints with the correction.

The original README receipt is also retained in the recovered model README, labeled historical, and in the [verbatim receipt with source blob identities](../../evals/loader-protocol/evidence/historical-6459afa.txt). Before strengthening, the recovered five-file version locally passed the 26 named and 16 control cases on Python 3.13.16. There is no new million-schedule receipt for the expanded model.

## Recovery changes and focused evidence (2026-12-01)

The independent oracle derives input identities, ordinals, pins, expiry, deletion, watermark bounds, billing, and cutover membership from action inputs and receipts rather than storage manifests or model maturity. It checks payload, version, generation, visibility and exact post-drain disposition. Random profile 8 explicitly exercises before-open and in-flight source expiry; randomizes ordering of hidden fills and marks, live loading, deletion, restore and successive correction. The original expiry regression remains.

| Invocation | Measured result (Python 3.13.16) |
| --- | --- |
| `python3 -B evals/loader-protocol/verify.py --named` | PASS 27 named; expiry regression still 46 checkpoints |
| `python3 -B evals/loader-protocol/verify.py --controls` | PASS 23 negative controls, each matching invariant **and diagnostic**, 16 distinct passing unmutated baselines |
| `python3 -B evals/loader-protocol/verify.py --schedules 2000 --start 0 --jobs 4` | PASS all 2,000 seeds, **136,598** invariant checkpoints |
| `--schedules 256` with `--jobs 1` and `--jobs 4` | Both exited 0; identical complete stdout/reported coverage and counts (17,735 checkpoints) |
| `--seed 17` | PASS profile 8, 164 checkpoints |
| `python3 -B evals/loader-protocol/mesh_vectors.py --check` | PASS 172 generated regression vectors current with Python decision functions (artifact check only) |

Sample profile counts (0–8): 233, 227, 214, 222, 209, 220, 207, 242, 226. Independently observed coverage counts below count schedules with the condition at least once; categories intentionally overlap.

| Condition | Schedules |
| --- | ---: |
| Actual committed log expiry | 226 |
| Source expired before generation opens | 226 |
| Pinned source expires while pending | 226 |
| Pinned expiry before first fill | 94 |
| Pinned expiry after fill | 132 |
| Pinned expiry after a mark | 87 |
| Expired pinned input published, not deleted | 224 |
| Nonempty generation | 661 |
| Live finish while generation pending | 226 |
| Pinned generation input deleted | 51 |
| Chunk refilled | 425 |
| Restore with pending generation | 123 |
| Successive correction of the same identity | 102 |

The seven additional negative controls specifically reject omitted acknowledged input (I1), a wrong pinned policy (I1), ignored log expiry (I1), reselecting input after expiry (I2), publication of hidden rows (I2), altered event payload (I2), and delayed rollup maturity (I5). The [receipt](../../evals/loader-protocol/evidence/recovery-focused.txt) contains every detection, boundary count and seed distribution. A random campaign remains bounded by its profiles. Several narrow races remain named only; the historical review transcripts and exact fixes are unavailable, so no claim is made that each of those review findings is reproduced. The controls check model mutations, not live production code.

## Mesh D20 theorem obligations

[Package](../../evals/loader-protocol/mesh/) has `[verify] law_roots = ["laws"]`, 11 active Int/Bool transition laws and 11 compiled regression test definitions (172 vectors) against the same decision functions executed in the Python model. The laws concern actual stream closure, fencing, finish, first charge, watermark publication, generation membership and cutover, generation selection, TTL, deletion/restore visibility, and rollup installation. They do not prove the entire simulator or the six global invariants. [Structural theorem specifications](../../evals/loader-protocol/mesh/laws-pending/README.md) retain the stronger obligations over identity sets, manifests, exact membership, ledgers, stream history and rollup aggregation under [M17 #41](https://github.com/snowdamiz/bind/issues/41). None of the active laws is claimed unsupported, verified, or falsified without a real checker run.

**Not run:** `meshc test evals/loader-protocol/mesh`, `meshc verify . --json`, `--verdict --emit-proof`, and proof replay on the exact D19 toolchain. Here `command -v meshc` exited 1 and the Mesh submodule is uninitialized (status `-61f423a8a32eff8ab929df84c10411b17e5ff088 vendor/mesh`).

## Remaining integration needs

- Re-run the full expanded seed interval, not a historical campaign or the focused sample. Attempted `t3 fork-exec -- python3 -B evals/loader-protocol/verify.py --schedules 1000000 --start 0 --jobs 4`; exit 75: “No copy of this machine could start: t3_fork_run requires an E2B or Modal chat with a forkable disk. Namespace and AWS ECS Fargate chats do not support forks.” **No full schedules executed by this invocation; no local fallback.**
- Build/use the recorded Mesh compiler and runtime; run the actual Mesh tests, active laws, verification/baseline preservation and nightly dual-checker verdict/proof replay. Record real checker reasons for any genuinely unsupported new law; route unresolved structural encoding and checker work through M17. Keep regressions.
- Integrate the separately owned §6 protocol corrections. Preserve the historical receipt and task gate status when consolidating the recovery changes; do not check off T1.4.0 on the basis of this focused result. Obtain the original three review transcripts/reproducers and map them to named regressions and removed fixes if available.
- Qualify closure and payload retirement on live R2, not only MinIO; qualify ClickHouse admission/drain, authoritative partition membership under lost responses/replica lag/token eviction, and pinned generations/ledger under actual restore. Prove or measure owner index retention and backup-chain source availability. Exercise actual read/cache deletion, TTL, dirty rollup invalidation and restore visibility with real storage.
- Replay the simulator's schedules against the real loader on the `make dev` stack nightly (1,000 at a time per §17), with retained regression cases and exact gate evidence. Real latency/throughput, watchdog, alerting, release-aware parsing and transport faults have separate integration gates.
