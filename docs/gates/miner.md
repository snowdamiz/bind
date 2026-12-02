# T2.6.4 — native Drain and Brain comparison

**Decision: keep Drain; do not switch to Brain. Qualification pending.**
The recovered Brain source, separate native adapter, comparison driver and
focused Python tests are present. Both native binaries built in the earlier
local recovery, but qualification failed and the paired comparison did not
run. The later source-only stage has not compiled or executed either miner.
See the [local recovery receipt](#local-recovery-receipt--source-only-stage).
The current benchmark has a
cross-window limitation that by itself precludes an FGA gain for this
window-local Brain. No current native quality, speed, memory, or law gate
is claimed green, for either miner. This is not a fresh T2.3.1 result;
see [native Drain recovery](miner-drain.md) for that gate.

[Section 17 switching rule](../plan/17-testing-evaluation.md#the-miner-comparison-decides-between-drain-and-brain)
· [Section 6 miner contract](../plan/06-ingest-storage.md#miner)

## Source and evaluation boundary

- Recover Brain's offline algorithm and three tests from
  [Bind `6459afa`](https://github.com/snowdamiz/bind/blob/6459afa/lib/miner/brain.mpl).
  The historical reading of
  [Yu et al., Brain §§III and V](https://doi.org/10.1109/TSC.2023.3270566)
  identifies §III as the evaluated batch algorithm; §V estimates frequencies
  using historical logs and leaves effective cold-start use open. The
  recovery therefore keeps the evaluated batch approach, not a claim that
  Brain is already a production online miner.
- Keep the longest eligible equal-frequency position pattern, ranking
  equal lengths by frequency. Restore unanimous higher-frequency parents
  and recursively fork on low-cardinality children, recomputing
  cardinalities on each fork. Count only literal words; partition by
  observed scope and exact token width. This is the historical Bind
  adaptation of Brain, not its authors' external executable.
- The shared production `Cluster` shape, current #52 Drain
  (`4405b3e`) and its current lexer/masking are retained. Brain now takes
  the same scan's original UTF-8 byte spans for each accepted member,
  uses the shared 512-byte-safe sample prefix (20 samples at most), and
  returns untracked singletons for oversized scope/body/token count.
  Empty object-only messages have an accepted empty trace. Brain does not
  have Drain's variable-width span generalization.
- A separate Mesh executable `evals/grouping/brain` buffers one project's
  unmatched arrivals; it invokes the actual `Brain.mine_brain_window`
  and emits the same assignment protocol as the unchanged Drain
  executable. Brain emits its final pattern for every member and
  contiguous counts within each cluster. Cluster IDs are unique for the
  replay (first member's arrival ordinal + 1), including rejected
  singletons and across windows. No truth IDs, template labels, CallSites,
  Python clustering algorithm or cross-window stitching are used by
  either miner.
- `native_brain.py` reuses #52's `native_drain.prepare` (observed
  formatter/object scope and byte provenance) and `finish` (assignment
  validation and final-pattern projection onto #40's raw scorer tokens).
  It additionally rejects any Brain span, a changing final pattern or a
  cluster ID that crosses windows. The canonical #40 generator, fixtures,
  token stream and scorer are unchanged. Opaque JSON IDs preserve string
  versus integer identity and arbitrarily large integer joins.
- This remains a standalone evaluation, not loader/registry integration.
  A live Brain option would need a quiet-window flush timer and a
  bounded buffering/overload policy per project; a cross-window
  cluster-matching policy would require a separate implementation and
  reevaluation. This experiment deliberately does not implement these
  policies or alter production Drain.

## Current corpus, frozen tuning and arrival clock

Only the canonical #40 synthetic `mined` condition is available here;
no captured `no_callsite` lines or Loghub data are used. The fixed
repo-disjoint split of `evals/grouping/callsites.json` is:

| Set | Repos | CallSites | True templates |
| --- | --- | ---: | ---: |
| Training | `synthetic-node-demo` | 8 | 8 |
| Held-out | `synthetic-swift-demo`, `synthetic-synthetic` | 22 | 22 |
| Full (includes training, diagnostic) | All three | 30 | 28 |

With default canonical generator seed 1729, tuning uses 1,000 bare
training records, shuffle seed 0. The #52 Drain integration is fixed
(no new retuning). Brain evaluates weights 25, 50, 75% crossed with
thresholds 2, 3, 5. Select highest FGA, then lowest jobs-per-template
proxy, then highest FTA, breaking any remaining tie by ascending grid
order. Freeze the winner before inspecting held-out/full scores.
**Current selected parameters: pending.** Historical 75/2 is the
standalone Brain adapter default only, not a measured #40 training
winner.

The comparison runs 4,000 records per held-out/full profile (the #40
default), on five distinct permutations with shuffle seeds 0–4, for
`bare`, `pino`, `prefix`. Both separately compiled miners receive
identical observed NDJSON for each pair; pair order alternates on odd
shuffles. The held-out bare shuffle-zero masking-off pair is an extra
ablation; the corresponding masked control is in the sweep. Mask-off
changes only native class masking, not formatter handling or token
boundaries.

Arrival time is assigned **after** shuffling, independently of the source
timestamp, body, opaque ID, schedule construction or truth:
`seen_ns = arrival_ordinal * 25,000,000`. This synthetic 40 unmatched
lines/s is fixed for all corpora, shuffles, profiles and sizes, not a
production rate measurement and not a rescaling to fit a batch.
Brain flushes before adding an arrival at or after first-arrival +
60,000,000,000 ns (half-open window) and flushes the final partial
window at EOF. Gaps start the next window at its first arrival, not
at a fabricated record. Drain is online; its current native replay
ignores the extra timestamp field.

### Cross-window split limit (current input-only check, not native scores)

| Set | Arrival span | Records per window | True templates present in both windows (all compared shuffles) | Template/window incidence |
| --- | ---: | --- | ---: | ---: |
| Training, shuffle 0 | 24.975 s | 1,000 | 0 | 8 |
| Held-out, each of shuffles 0–4 | 99.975 s | 2,400 + 1,600 | 22 / 22 | 44 |
| Full, each of shuffles 0–4 | 99.975 s | 2,400 + 1,600 | 28 / 28 | 56 |

This layout and incidence were observed by generating the current #40
corpus and joining the arrival-window membership to its truth **only
for reporting**. All formatter profiles share the same logical ID
permutation and arrival clock. Because every held-out/full true
template appears across both windows and Brain has disjoint cluster
IDs per window, no Brain cluster can equal a complete gold line set.
For this configuration the mathematical ceiling on its whole-corpus
GA/FGA/FTA is zero (PA is not bounded this way), and the
jobs-per-template proxy has a floor of 2 even with perfect clustering
inside each window. These are deductions, **not native measurements**.
The driver reports actual per-shuffle crossing counts, exact-group
ceiling and cost floor alongside the unchanged whole-corpus scores.
It never rewrites gold groups by window, merges output IDs by template
text, omits cross-window records, shortens the replay, compresses
arrival timestamps, or hides the resulting split failure.

## Current scores and resource measurements

**Pending compiled replay** for all 60 masked runs (2 corpora × 3
profiles × 5 shuffles × 2 miners), 2 ablation runs and 10 training runs.
The comparison driver `python3 -B -m evals.grouping.compare_brain`
produces a JSON receipt containing all runs, per-profile/miner median,
min, max and range for GA, PA, FGA, FTA, estimated cost, throughput,
peak RSS, CPU and wall time, plus the paired switching checks.

| Corpus | Profile | Drain GA/PA/FGA/FTA | Brain GA/PA/FGA/FTA | Median FGA/variation and cost | Lines/s and peak RSS |
| --- | --- | --- | --- | --- | --- |
| Held-out | Bare | Pending | Pending | Pending | Pending |
| Held-out | Pino | Pending | Pending | Pending | Pending |
| Held-out | Prefix | Pending | Pending | Pending | Pending |
| Full | Bare | Pending | Pending | Pending | Pending |
| Full | Pino | Pending | Pending | Pending | Pending |
| Full | Prefix | Pending | Pending | Pending | Pending |
| Held-out bare, mask-off shuffle 0 | Bare | Pending | Pending | Pending | Pending |

Jobs per ground-truth template counts distinct predicted cluster IDs
incident to each true template and averages that count. Templates per
cluster counts distinct true templates incident to each predicted
cluster and averages that count. The driver also reports the number
of split templates and merged clusters. These are cost proxies, not
actual scheduled Jobs/model calls; the 5-record/60-second eligibility
rule, daily singletons, retries and deduplication aren't modeled here.

Throughput is scored records / measured wall seconds. A timed child runs
one native Mesh actor replay; its elapsed time covers process startup,
NDJSON input parsing, mining and output serialization, including
Brain's actual full/EOF flushes. The Python formatter preprocessing,
trace projection and scorer run outside the measured region, identically
for both sides. `/usr/bin/time` reports child peak RSS in bytes
(normalizing Linux KiB and Darwin bytes) and CPU seconds; it includes
runtime, buffered rows, lexer traces and adapter allocations, **not**
an isolated per-actor heap measurement. Host one-minute load is retained.
This is a single-project process measurement, not concurrent-actor
capacity or real arrival-to-new-shape latency. A replay runs as fast
as possible; it does not sleep for the simulated 60 seconds. Native
errors, timeouts, missing time/RSS, missing/duplicate assignments,
out-of-order revisions or impossible projections terminate the driver
with failure, not dummy scores.
Exit zero means the requested replay completed, not that either miner
passed its quality/throughput gate; the receipt and stderr summary
explicitly state those decisions.

### Conservative switching criterion

Section 17 requires FGA gain > 0.05 and > the shuffle range, no worse
jobs per template, and throughput covering the unmatched-line rate.
The executable decision is conservative:

1. Require the complete five-shuffle, three-profile masked sweep on
   held-out **and** full plus the masking ablation. Use seed 1729 and
   at least 4,000 records per sweep; smaller or other-seed diagnostics
   cannot qualify a switch.
2. In **every** masked profile/corpus, require Brain minus Drain median
   FGA to exceed both 0.05 and the sum of their individual FGA ranges;
   numerical equality fails. Require Brain jobs per template not worse
   as a median **or on any paired shuffle**. Require Brain to meet the
   standalone miner GA ≥ 0.85 and FGA ≥ 0.60 thresholds on every
   masked run. Report Drain's standalone pass/failure independently;
   keeping it is not asserting its current gate is green.
3. Require the slowest observed masked Brain throughput to cover a
   measured required per-project unmatched rate, with an explicit
   measurement receipt (`--unmatched-rate` and
   `--unmatched-rate-evidence`). The synthetic 40 lines/s is not that
   receipt. Without it the throughput gate is unqualified.
4. Otherwise keep Drain, even if one favorable run or aggregate could
   suggest a switch. A production decision also needs the absent
   captured `no_callsite` inputs, quiet-window/buffering policy,
   concurrent-project measurements and independent qualification.

The actual crossing geometry already rules out an FGA improvement for
this window-local algorithm on the current default benchmark. The
measured rate is also absent. **Drain stays**; current native
FGA/FTA/PA/GA, job/merge proxies, five-shuffle ranges and timing/RSS
remain to be measured and recorded. Do not mark T2.6.4 complete from
the source recovery or this mathematical observation alone.

## Historical receipts — different benchmark, not current qualification

[Archived `6459afa:docs/gates/miner.md`](https://github.com/snowdamiz/bind/blob/6459afa/docs/gates/miner.md)
records the earlier 1,000-line, 9-/15-template JS generator/scorer
comparison (five shuffles, three formatter profiles), with both
miners compiled using Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088` at opt level 2.
The archived training winner was 75/2. All the earlier 1,000-line
replays fit one Brain window. The earlier report retained Drain
because Brain lost the held-out FGA and jobs tests and production
throughput was unqualified. The following is an excerpt of those
historical medians; each listed FGA had shuffle range 0. The archive
also contains the complete GA, PA, FTA, cost and performance ranges.

| Corpus / profile | Drain FGA | Brain FGA | Drain jobs/template | Brain jobs/template | Drain / Brain lines/s | Drain / Brain peak RSS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Held-out bare | 0.8421 | 0.1429 | 1.1111 | 2.6667 | 3460 / 3163 | 18.66 / 21.09 |
| Held-out Pino JSON | 0.8421 | 0.3030 | 1.1111 | 2.6667 | 1036 / 982 | 19.03 / 22.23 |
| Held-out timestamp/level | 0.8421 | 0.2000 | 1.1111 | 2.6667 | 2444 / 2019 | 19.22 / 22.00 |
| Full bare | 0.9032 | 0.1277 | 1.0667 | 2.6667 | 3891 / 3092 | 18.44 / 20.84 |
| Full Pino JSON | 0.9032 | 0.2963 | 1.0667 | 2.6000 | 997 / 715 | 19.13 / 21.92 |
| Full timestamp/level | 0.9032 | 0.1224 | 1.0667 | 2.6000 | 1523 / 802 | 19.30 / 21.53 |

The archive's historical 10,000-record full Pino run spanned 254.85
seconds in five windows. It recorded Drain FGA 0.5909 and Brain FGA
0.0000, jobs/template 1.9333 versus 13.0667 and throughput 1008 versus
1053 lines/s. That is consistent with the cross-window limitation;
it is **not** a current score. Its shared Mac execution, old generator,
projection, and toolchain differ from #40/#52 and the current replay.
The #40 [Python reference baseline](../../evals/grouping/REPORT.md)
is also not a native result. Neither historical receipt is a
qualification substitute.

## Original focused source checks and hosted qualification

Ran in the original source recovery workspace, before the combined parent:

```sh
python3 -B -m unittest evals.grouping.test_native_brain -v
```

**10 passed, 4 skipped** (require `BIND_BRAIN_BINARY` pointing at the
compiled adapter). These tests explicitly exercise the fixed clock,
boundary/gap layout, canonical repo split and five aligned permutations,
wire ID isolation, current projection validator, cross-window/invalid
final-pattern rejection, cost incidence, timing units, and decision
gating. Fixtures for projection and decision tests are not a Python
Brain miner. The opt-in integration tests exercise actual native
boundary and EOF flush, invalid times, class masking and byte projection
across profiles, object scope, exact width, and untracked singletons.

The input-only generation/layout check above covered all five default
held-out/full permutations; no native mining was run. Read-only byte
comparisons confirmed the existing Drain source, its tests and package,
its Mesh/Python adapters, and canonical corpus/callsites/scorer match
`4405b3e` exactly. Eight Mesh regression definitions (including the
three historical tests) cover window timing, weight/tie-breaks,
parent/child forks and recursive recomputation, masked/shape partitions,
trace offsets, sample cap and rejections. The new scalar D20 laws are
in [laws/brain.law](../../lib/miner/laws/brain.law); custom token and
collection obligations are in
[laws-pending/brain.law](../../lib/miner/laws-pending/brain.law) and
[structural proof sketches](../../lib/miner/laws-pending/brain.md)
([M17 #41](https://github.com/snowdamiz/bind/issues/41)).
The pending classification reflects documented domain gaps, not an
observed checker verdict. Parent qualification must run the actual
pinned verifier, classify concrete candidates, and fix failures rather
than hide a failed active law. No active Drain laws moved.

`command -v meshc` found no executable and the local `vendor/mesh`
directory is uninitialized. No native build, compiled test, verifier
or performance run was done here. Parent owns publication and hosted
qualification. On a hosted runner with the compiler/runtime built from
the integrated Bind revision's **actual** Mesh gitlink, set absolute
`MESHC`, `MESH_RT_LIB_PATH` and `MESH_TEST_RT_LIB_PATH` to matching
qualified artifacts. Record source pin, compiler/runtime hashes,
stdout/stderr and exit status, including any failures. Example
qualification command (from repository root, in a disposable fork):

```sh
t3 fork-exec -- bash -lc '
  set -euo pipefail
  : "${MESHC:?pin-qualified compiler}"
  : "${MESH_RT_LIB_PATH:?matching runtime}"
  : "${MESH_TEST_RT_LIB_PATH:?matching test runtime}"
  export MESH_RT_LIB_PATH MESH_TEST_RT_LIB_PATH
  pin=$(git rev-parse HEAD:vendor/mesh)
  version=$("$MESHC" --version)
  printf "Recorded Mesh pin: %s\nCompiler: %s\n" "$pin" "$version"
  case "$version" in *"$pin"*) ;; *) echo "Mesh pin mismatch" >&2; exit 1 ;; esac
  scratch=$(mktemp -d)
  trap '\''find "$scratch" -depth -delete'\'' EXIT
  "$MESHC" test lib/miner
  (cd lib/miner && "$MESHC" verify . --json)
  "$MESHC" build evals/grouping/drain --opt-level 2 --output "$scratch/bind-drain"
  "$MESHC" build evals/grouping/brain --opt-level 2 --output "$scratch/bind-brain"
  BIND_BRAIN_BINARY="$scratch/bind-brain" python3 -B -m unittest evals.grouping.test_native_brain -v
  python3 -B -m evals.grouping.compare_brain \
    --drain-binary "$scratch/bind-drain" --brain-binary "$scratch/bind-brain"
'
```

The final command defaults to tuning followed by the complete comparison
and prints the JSON receipt to stdout, with progress on stderr. For
separate hosted runs use `--mode tune` and then `--mode compare
--weight <training winner> --branches <training winner>`, preserving
the tuning receipt. Add rate and evidence only after an actual required
unmatched-rate measurement. Keep large results in hosted storage and
record links in this report. Run pending-law classification on the
committed candidate using the pin-qualified procedure in the governing
Mesh law gate. Do not reuse the historical pin or a Python reference
miner in place of either native binary.

Before marking the task done: run the compiled regressions and laws,
perform the current native comparison and masking ablation, and replace
the pending current measurements with the actual five-run score/range
and resource receipts (or explicit failed qualification). The decision
must not conceal the across-window split or any #52 standalone target
miss.

## Local recovery receipt — source-only stage

The initial local recovery is commit
`b1d91da8862e5ee0a8072e57aeb690367a855bd6`, applying the #56 delta
from `26e0cfaa4a6de0c57f01652cbdeb463bc6cf3bea` to
`ffb2a492bbb26fbc25521fbe43c1240e0732fca8` over combined parent
`590275d49c039003beb339e383a3e18c6e9f2896`.
That parent merges landed main `48fc8f8ed346a6513c0cbd51c603dcc1a44f69f8`
and preserved Drain `4ee47f9f17cef5a497c37d6d24f86e6aade5bcdc`,
without changing the Drain source `867789638e449abc17943a1bb03bd651be946c1c`.
The recorded and previously checked compiler pin is
`26acb0a048f590ed79d419cdee3caa04f71e621c`.

Prior actual logs at `/tmp/bind-pr56-brain.wOnx1X/` retain both successful
Linux/amd64 replay builds, 29 passing Drain Mesh regressions, the 13
Brain test binding errors (E0009), 65 passing and one failing compiled
Python regression, and three formatting failures (X0201 in `brain.mpl`,
`brain.test.mpl`, and the Brain adapter's `main.mpl`). The active
miner-law inventory listed ten laws: eight verified, Brain
`prefer_root/6` unverified (V0002, scalar decision BDD node limit
500000), and inherited Drain `whitespace_width/3` unsupported (V0003,
explicit return). The strict pending-law gate and paired comparison did
not run before the disk stop. No law bodies or their classification
are changed in this stage; M17 and #52 remain blockers.

| Prior receipt | SHA-256 |
| --- | --- |
| `compile-run.log` | `3084899438d67c79c31ae9a915ea426581eca0729759c83853b9e5218f64ae85` |
| `miner-tests.log` | `9b66722743f7e3d8cfcbc52fa28ddd2e632e088662acc01f0a306c512320a9d0` |
| `miner-laws-list.log` | `9ae6f3498820e0047df0a6e7bf5201b667d123e2a0e15aa3a7b509655a74f1d4` |
| `miner-laws.log` | `40dea7a2d5c10d16683af84e395fbd21ac99df5b0bf1e879122d613e855b95b7` |
| `python-regressions.log` | `106cf2ae1e99b27b380d432df9531f1d0eb211d6dd149f6465273bf09e4faf7f` |

The new stage is limited to Brain-owned regression source and this
receipt. Diagnosis:

- Every recorded E0009 is a field read on the nested public
  `Miner.Cluster`, not a missing field in that struct. The pinned
  compiler's `compiler/mesh-pkg/src/project.rs::build_import_context`
  collects the directly imported modules. In
  `compiler/mesh-typeck/src/infer.rs`, `infer_with_imports_impl`
  registers their exported struct definitions, while
  `NominalContainment` propagates only semantic facts about hidden
  nominals; field access looks up a registered struct definition.
  The Brain adapter, which built at this pin, already imports
  `Miner.Cluster` explicitly. The Brain test now does likewise,
  with every existing Mesh assertion and test body unchanged.
  This is a missing direct import under the pinned source-visibility
  contract, not evidence of a compiler defect in this test.
- Python's default JSON separator leaves a space after the colon in
  the rejected Pino message, so the canonical scorer recognizes
  a separate static `{"msg":` token followed by 129 dynamic tokens.
  A compact wrapper has 129 tokens, all overlapping the rejected
  message. The unchanged shared `prepare` and `finish` projector
  agrees with canonical `tokens.render` on both layouts in a
  source-only check using explicit untracked wire fixtures, not a
  simulated miner. The Brain integration assertion now requires
  the exact spaced-token projection for both rejected records and
  also checks the actual untracked flag and empty wire spans.
  Its other group and projection assertions are unchanged. A new
  always-enabled protocol test locks both layouts.

Source-only verification: `python3 -B -m unittest
evals.grouping.test_native_brain evals.grouping.test_native_drain
evals.grouping.test_grouping -v` (both native binary variables unset)
ran 67 tests: **56 passed, 11 native tests skipped**. Git comparisons
show the canonical #40 files and all inherited Drain files, including
their tests and active/pending laws, are unchanged. No compiler,
container, executable replay, new worktree or hosted operation was
used in this source-only stage (host free space approximately 3.2 GiB).
The prior compiled failures are not claimed resolved until the pinned
compiler and compiled regressions run again.

Next executable gates, once disk is safe:

1. Verify the artifact checksums and recorded gitlink; run pinned
   formatting on the three reported Brain files, then `fmt --check`
   on the miner and both replay packages.
2. Run `meshc test lib/miner` (including the eight Brain tests);
   independently run the active law inventory/verifier and the strict
   committed-source pending-law gate (`scripts/ci/check-pending-laws.py`).
   Retain actual failure codes and law requirements; only actual V0003
   qualifies as unsupported. Resolve M17 failures without weakening
   the proof obligation.
3. On the exact resulting commit, qualify both opt-level-2 native
   specimens and run all canonical, Drain and Brain Python regressions
   with both binary variables set. Preserve the old receipts too.
4. Run the full unchanged comparison (training, three profiles, five
   shuffles, held-out and full, masking ablation). Retain raw receipts,
   and apply the section 17 decision to actual scores and qualified
   resource evidence, not translated CPU throughput.

No new comparison measurements, target pass, task completion, or
shipment is claimed. Fresh independent review, #52 qualification, and
actual hosted acceptance remain outstanding. No push, retarget, new
pull request or merge was made.
