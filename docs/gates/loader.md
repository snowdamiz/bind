# Loader matcher gate (T0.3.2)

**Recovery status (2026-12-01): production gate unqualified.** The target is
**50,000 lines/s/core** for match and extract, with zero mismatches and a
five-run median on native Linux x86-64. This report separates the historical
simple-trie benchmark from the actual production `lib/matcher` rerun.
See [section 6](../plan/06-ingest-storage.md#prefix-tree) and
[section 17](../plan/17-testing-evaluation.md#load-tests-measure-the-section-6-targets-and-failure-tests-break-one-part-at-a-time).

| Witness | Median lines/s/core | Range | Correctness | Status |
| --- | ---: | ---: | --- | --- |
| Historical simple trie, macOS, Bind [#22](https://github.com/snowdamiz/bind/pull/22), `a6ab969` | **23,844** | 18,974–52,571 | 990,000 hits, 10,000 misses, zero errors/run | Below target; historical observation, not Linux or production evidence |
| Recovered simple trie, Linux x86-64 | — | — | Pending compiled replay | Baseline only, even if above target |
| Production `lib/matcher`, Linux x86-64 | — | — | Pending compiled replay | **Not passed** |
| Production segment read → ClickHouse insert | — | — | Pending end-to-end gate | Not measured by either trie replay |

## Historical result on macOS (unchanged receipt)

Five runs on an Apple M5 Pro with 15 cores and macOS 27.0.1 measured a median of
**23,844 lines/s** on one parser thread. The range was 18,974 to 52,571 lines/s.
macOS could schedule that thread on different cores. Throughput used wall
time in the timed region.

| Run | Timed seconds | Lines/s | Whole-process CPU seconds | Replay wall seconds |
| --- | ---: | ---: | ---: | ---: |
| 1 | 52.703 | 18,974 | 5.113 | 58.368 |
| 2 | 49.767 | 20,093 | 5.157 | 57.719 |
| 3 | 34.318 | 29,139 | 5.068 | 37.827 |
| 4 | 41.939 | 23,844 | 5.057 | 45.006 |
| 5 | 19.022 | 52,571 | 5.119 | 23.377 |

All five runs checked 58,269,393 input bytes each. Each run found 990,000
matches, 10,000 expected misses, and zero mismatches. Every run produced the
same output digest as the generator.

```text
4eeeb4849d7aff7ff2633037543a7dc153af2d464c76fe3ffdf6a8d70242a9ea
```

Changing one expected integer in a 10-line control caused one mismatch.
The runner rejected that shard and its digest still matched the original
values. The three Mesh tests passed.

The host's one-minute load average was 490 at the start and 223 after the
runs. Other compiler and VM workloads stayed active. The matcher spent most
of its wall time off CPU. The whole child processes, including startup,
reads, and checking, processed a median of 195,565 lines per CPU second
(range 193,901 to 197,754). Peak shard RSS was 40.8 MiB. A separate
`sample` attempt timed out, so the CPU cost within the parser is unprofiled.

The run used `meshc 0.1.8` built from candidate
`61f423a8a32eff8ab929df84c10411b17e5ff088`, with `--opt-level 2` and the
release runtime from that same SHA. An exploratory two-pass version that
retained every match before rendering aborted in string concatenation with
the debug runtime. The measured version renders each match as it is produced.

This is evidence about the separate simple matcher, not the code in
`lib/matcher`. Do not treat the historic CPU-time rate as affinity-pinned
wall-clock throughput, or 23,844 as the target.

## Common corpus and timed interval

Both paths use the same historical generator, unchanged record order and
catalog: 1,000,000 generated text bodies, 500 templates, seed `613021`.
Each template accounts for 1,980 expected matches. There are 10,000 expected
misses. The runner now refuses a full generated corpus unless counts,
58,269,393 input bytes and the ordered manifest digest match the historical
receipt above. There is no checked-in generated million-line dataset.

The benchmark times body tokenization, matching, field binding and rendering
the canonical typed output row. File reads, newline splitting, trie
construction, manifest comparisons and SHA-256 hashing are outside the
interval. Each run sums the timed intervals of twenty consecutive
50,000-line shards. Each shard checks exact row equality (template ID,
type tags, capture order and values, or `-`), reports hits, misses and
mismatches, and hashes the actual output rows. The runner independently
checks all counts and the shard digest against the Python generator's
manifest; the round digest hashes the twenty binary shard digests in order.

Both paths use signed integers, finite floats, words and an Until hole
bounded by a following literal. The corpus includes Unicode text, literal
versus integer/float/word overlap, original multi-token captures including
commas and repeated spaces, repeated candidate Until anchors and expected
misses. No Regex is used in the benchmark's matching path.

### Simple baseline

`evals/gates/loader/simple` contains the recovered historical test-only application and its
local `Matcher` module. Both packages are siblings rather than nesting one
package inside the other, so the production consumer cannot resolve that
local `Matcher` instead of its real dependency. It retains the original tokenizer (ASCII space,
tab, CR, LF, equals and comma), typed trie, one-to-eight-token Until,
tie-breaks and renderer. The only matcher logic refactoring names the
existing ID and literal-count comparisons for D20 laws. Its response is
now explicitly tagged `simple` to prevent misattributing its throughput.

### Actual production matcher

`evals/gates/loader/production` is a separate Mesh package depending on
`lib/matcher` (and its parser/record dependencies). The adapter translates
the same catalog into actual `Matcher.Step.Literal` and
`Matcher.Step.Wildcard(HoleClass.Integer/Decimal/Word/Until)` inputs and
preserves explicit token separators around literals. It constructs the
trie with `Matcher.add_template` before timing and calls the production
`Matcher.match_body` once per timed input. It uses the hit's actual
template ID and that template's catalog-declared capture classes to
render original capture text into the same typed rows, including numeric
conversion and finite checks in the timed interval. It never uses the
gold manifest to pick a template, type, value or a match. A matcher error,
unknown ID, arity mismatch or failed capture conversion fails the replay;
only an actual successful `None` is a miss. Its response is tagged
`production`.

This is a measurement of the production **text prefix trie plus capture
rendering**, not of all hole classes, the published parser-spec transform
pipeline, redaction policy, registry acquisition, routing, or storage.
Production has deliberately richer lexical and path-selection semantics
than the simple trie outside this common workload. A disagreement on this
workload is a failure, not permission to change the corpus or bypass
the actual matcher. The segment-to-insert result remains a distinct
section 17 prerequisite.

## Qualification commands on the recorded Mesh toolchain

On a native Linux x86-64 runner, use the recorded qualified Mesh source
SHA (D19) with both matching release runtime archives, not the historical
candidate merely because it once ran. For a source build,
`MESH_RT_LIB_PATH` and `MESH_TEST_RT_LIB_PATH` must point at that source's
matching `libmesh_rt.a` and `libmesh_test_rt.a`. Record the gitlink,
compiler version, SHA, host CPU, affinity CPU, load and build invocations
in hosted logs. From the repository root:

```sh
git ls-tree HEAD -- vendor/mesh
git -C vendor/mesh rev-parse HEAD
meshc --version
python3 -B -m unittest discover -s evals/gates/loader -p 'test_*.py' -v
meshc test evals/gates/loader/simple/tests/matcher.test.mpl
meshc test lib/matcher/tests/matcher.test.mpl
meshc test evals/gates/loader/production/tests/production_gate.test.mpl
(cd evals/gates/loader/simple && meshc verify . --json)
(cd evals/gates/loader/production && meshc verify . --json)
```

These are qualification commands, not local receipts. Run the following two
replays as independent hosted steps/jobs so a baseline failure does not
suppress production. Use a quiet runner and use `--cpu N` on **both**
invocations if selecting a reserved CPU rather than the first allowed
logical CPU.

Simple baseline:

```sh
set -eu
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
meshc build --opt-level 2 --output "$out/simple" evals/gates/loader/simple
python3 -B evals/gates/loader/run.py "$out/simple" --implementation simple --smoke
python3 -B evals/gates/loader/run.py "$out/simple" --implementation simple --rounds 5
```

Production (must use the production package):

```sh
set -eu
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
meshc build --opt-level 2 --output "$out/production" evals/gates/loader/production
python3 -B evals/gates/loader/run.py "$out/production" --implementation production --smoke
python3 -B evals/gates/loader/run.py "$out/production" --implementation production --rounds 5
```

The runner checks the executable's implementation tag and records its SHA-256;
the optimized-build provenance comes from the logged build command and pinned
toolchain, not a claim made by a supplied binary. The smoke step only uses
the first 100 rows and all 500 templates, and alters one expected integer
after a clean replay. The executable must report exactly one mismatch with
the same actual digest, and the runner must reject the altered manifest.
For the actual gate, the full five rounds must complete, all with the
historic fingerprint and zero errors. The median is unrounded for the
threshold comparison. The full production result below 50,000 returns
nonzero, even when some individually measured rounds are above target.
The simple result also returns nonzero below target, but never emits a
production pass. Smoke and fewer than five rounds are explicitly
development-only. Five rounds on an unqualified environment cannot pass.

Each shard runs one parser thread, one Mesh scheduler worker and Linux
process affinity to a single allowed logical CPU, with nice +10 (no
assumption that this is a physically isolated core). Both programs have
a 30s shard wall limit, 25s soft/26s hard child CPU limit, and a 512 MiB
Linux address-space cap; total budget is 900s child CPU and 1,200s wall
per invocation. The historical runner used 4s/5s shard CPU and 60s total
CPU/600s wall; the total CPU limit was insufficient even for five target
rounds on a saturated core (100s before startup and checking). The
workload, timing scope, affinity, address-space cap and threshold remain
the same. Budget exhaustion, compiler or process failure, malformed
report and correctness failure are explicit failures, not a lower
sample count or an inferred median. Each completed round reports
wall-rate, whole-child CPU rate, replay wall time and cumulative child
peak RSS. Report the actual limiter using host counters/profile evidence.

## Upstream Mesh dependency / next qualification

The recovery checkout has an empty `vendor/mesh` and no `meshc` available.
There has been no current optimized build, native matcher replay, or law
verdict here. Upstream Mesh #50 is a reported possible production-matcher qualification
blocker; its status has not been checked locally. If the real dependency path
fails while compiling or executing on the recorded pin, preserve the
compiler/runtime diagnostic and a minimal upstream reproduction, qualify
the fixed upstream compiler/runtime through D19, then run the same tests,
laws, optimized builds, smoke/negative controls and five full rounds on
that pin. Do not substitute the simple trie, change hole classes, skip
failing records, use level 0 for a threshold claim, or publish a lower
threshold. A failed production threshold initiates T0.3.3/M26 profiling
and Mesh fixes; report the actual before-and-after medians, ranges and
upstream PRs. The observed historical baseline alone cannot close that
decision. Pending D20 obligations for the two test packages are recorded in
[baseline laws-pending](../../evals/gates/loader/simple/laws-pending/README.md) and
[production laws-pending](../../evals/gates/loader/production/laws-pending/README.md),
tracked under Bind M17 #41.

## Local recovery evidence

Only the small Python runner regression suite was executed here:

```sh
python3 -B -m unittest discover -s evals/gates/loader -p 'test_*.py' -v
```

Six tests passed (2026-12-01): historical catalog/selected rows, a 100-row
smoke corpus covering each workload variant, exact count/digest/label
rejection, corrupt-manifest control logic, five-round verdict/exit
handling, and a real child-process Linux affinity/address-space check.
The manifest/response-control unit tests mock the Mesh response; they are
not native matching evidence. No million-line corpus, native benchmark
binary, install, or full build was created locally. Hosted CI and
production matcher timing remain for qualification.


## Current restack and qualification (2026-12-02)

The historical hosted production receipt from [run 46798070669](https://github.com/snowdamiz/bind/actions/runs/46798070669),
artifact 15564896911, records tested merge commit
`87fe0ff21d4802cea08f93db45f36a7a58a2c0d7` and pin
`f8050490b4c5729505fa6028deaa2dd2607fb789`.
Downloaded receipt SHA-256: `5a00cd72c5aa09803eddbf705cb369eeb14d520017f482cc482e5be7dca93ad6`.

All five one-million-line rounds report 990,000 matches, 10,000
intentional misses, zero errors, and identical expected digest
`4eeeb4849d7aff7ff2633037543a7dc153af2d464c76fe3ffdf6a8d70242a9ea`.
The measured median is **25,515.158 lines/core/s** (range
25,068.948–27,670.980), below the 50,000 target. Whole-child CPU
rates range from 24,488 to 27,032 lines/s; the similar CPU and wall
times are consistent with CPU-bound work but do not identify the
responsible routine. This is evidence to start T0.3.3/M26 profiling,
not a qualification or a claim about the newer pin.

Local combined source: `a44efed03165dc38d5dfb5672a3797c3eb05a41e`,
integrating actual Bind main `7afa32d286d41b74163bf958d8f0d82883bd74e3`
and retaining the #22 task patch and all prior law requirements.
Recorded Mesh pin: `768c8edf54514d732982a986853ab7a8d55eeb86`.

An isolated, network-disabled Linux/amd64 container on the macOS
arm64 host used the retained checksum-verified exact-pin compiler and
matching runtime. Results:

| Check | Outcome |
| --- | --- |
| Runner regressions (including Linux affinity and limits) | PASS, 6/6 |
| Native matcher tests | PASS, 30/30 |
| Simple and production package tests | PASS, 4/4 and 2/2 |
| Both optimized executables | Built |
| Both 100-line smoke runs and corrupt-manifest controls | PASS |
| Matcher active law inventory | FAIL, E0069 unknown ScanInput in collect_block |
| Current native five-round throughput | NOT RUN |

Both smoke runs preserved the expected 100-row digest and detected
the deliberately wrong expected value without changing the actual
digest. They are development-only runs under CPU translation and
resource contention, not performance qualification. The provisional
laws remain in the active root; E0069 is not V0003 and no proof or
unsupported qualification is inferred. M17 remains required.

Local receipt: `/tmp/bind-pr22-local-receipts.aySpoj/linux.log`, SHA-256 `9f487ff317a3b11de0ac2b5c6ff1d463cb2e26ef6f998fe7dd61d087148bc8a8`.
The task remains open; do not publish this unqualified candidate or
alter the workload, active law inventory, threshold, or native
qualification predicate.

## T0.3.3 exact-pin local hot-path investigation (2026-12-02)

**Verdict: native throughput qualification remains inconclusive.** The
historical native five-round median is still 25,515.158 lines/core/s on
the earlier f805 pin; there is no current native number to compare it
against. The 50,000 lines/core/s threshold and the full 1M × 5 production
gate, generator fingerprint, timing boundary, typed holes, and correctness
predicate are unchanged.

The recovered head `050145d9105b375f53dad68d75420a7a04379ea1` was
restacked as `18988415076bba033cafd333fd2773ac76fa0c65` directly on landed
D19 #67 main `48fc8f8ed346a6513c0cbd51c603dcc1a44f69f8`. Optimized
source: `335a6f90831ac4050c1b3ff8fb038e5faac6d914`. Both use the same
recorded `26acb0a048f590ed79d419cdee3caa04f71e621c` gitlink with no
task-owned Mesh change. The original recovery checkout and receipts
remain intact.

The retained hosted Linux x86_64 artifact (D19 run 46838905209,
artifact 15583888519) was mounted read-only and its manifest checked.
`meshc --version` returned the exact pin; the executable and runtime
SHA-256 values are:

| Artifact | SHA-256 |
| --- | --- |
| meshc | `ba7173435f9b9bc4d17539afb54eb6b2d3442fe3c0f17c90cd4c6f858a9056be` |
| libmesh_rt.a | `c13cd0a4e2e01e3139eeaaaaa929dfc6988d1ec1e33f160e48cd56de207f8dcb` |
| libmesh_test_rt.a | `95d890984f0fb19ad26a5192fc272038dea24fbb78cb52984ecfc00df80bd95f` |

No compiler was rebuilt. The host is macOS arm64, with a 15-logical-core
count and initial load average 7.73/6.32/7.14. All execution below is
translated Linux/amd64 in an existing network-disabled container, capped
at two CPUs and 3 GiB RAM (one CPU and 2 GiB for separate law checks).
This is neither a native runner nor an isolated physical core. The
benchmark checklist therefore permits only development diagnostics,
not a speedup or target claim.

### Production work and change

The timing region in the production gate includes every
`ProductionGate.render_row`: actual trie search, capture extraction,
typed adapter conversion, and result construction. It excludes catalog
compilation, corpus reads, manifest comparison, and output hashing.
The diagnostic instrumented the actual matcher in a disposable source
copy, using `Monotonic.now_nanos` around tokenize, walk and capture
construction and counting candidate iterations in `walk`. On the
restacked baseline with 2,000 consecutive generator indices, walking
accounted for 26.26 ms of 32.89 ms of instrumented matcher stages.
A separate initial instrumented replay also identified walking as the
largest stage. This locates redundant work in the production search;
it is not a native runtime CPU profile, and instrumented timing is
not comparable to the uninstrumented gate.

- Whole-token, nonjoined literals in a same-first-byte sibling group
  have at most one matching key. At a token start, and only when the
  node has neither joined-before nor joined-after variants, slice the
  exact UTF-8 token and get the existing `(text, false, false)` map
  key directly. All candidate edges at that node share the original
  full-token equality condition; the key is unique. Single-edge,
  partial-token, and joined-literal cases retain the original bytewise
  path. Continue to apply the original maximum-literal pruning. No
  tokenizer or capture-span calculation changes.
- When a wildcard child is inserted, cache its class membership in the
  original absolute `wildcard_order` rank sequence; do not enumerate
  or probe absent classes on every record. The map remains authoritative,
  and the cached sequence is rebuilt with every persistent insertion.
  The search visits exactly the original present classes with the
  original ranks; ranks are not compressed when a class is absent.

The separate diagnostic measured the following actual work on the
same 2,000 rows (counts, not throughput):

| Work in instrumented matcher walk | Restacked baseline | Candidate |
| --- | ---: | ---: |
| Entered trie states | 17,056 | 17,056 |
| Retrieved literal candidates examined | 46,732 | 11,092 |
| Wildcard class candidates probed/visited | 47,960 | 7,528 |
| Whole-token exact-key lookups | 0 | 3,960 |

The last count includes exact lookups even if the key is absent;
literal candidate count includes a retrieved exact hit or every
ordinary sibling before pruning, not hidden byte-comparison counts.
Both actual gate responses have 1,980 hits, 20 misses, zero errors and
SHA-256 `e22881d51da49ebd7f8323bbf8bbfc745bfb1a0d037f5e6352abb172851903d4`;
the 2,000 rows cover all 500 templates. Additionally, the per-row
instrumented selected template ID and ordered `start:stop` capture
byte spans are identical across both sources, including misses.

A separate uninstrumented five-pair A/B replay on that same bounded
slice used the runner's real single-CPU affinity, nice +10, scheduler
worker limits and child CPU/address-space limits. Each of the ten
results passed the manifest checker. For reproducibility only, match
region times (median; range) in this translated environment were
baseline 28.200 ms (28.144–28.639 ms) and candidate 20.174 ms
(20.040–20.619 ms). These small-slice observations cannot be compared
with the historical native full-corpus threshold. The actual runtime
limiter and parity on a native host still need investigation. No
extrapolation or speedup claim is made.

### Focused correctness and law status

| Check on exact pin | Result |
| --- | --- |
| Python runner regressions | PASS 6/6 |
| Compiled production matcher tests | PASS 33/33 |
| Compiled simple/production gate tests | PASS 4/4 and 2/2 |
| Optimized executables from final source | PASS, byte-identical to prior development replay |
| Both 100-row smoke and corrupt-manifest controls | PASS |
| 2,000-row exact IDs and byte-span differential | PASS |
| Existing four scalar gate laws and actual restacked requirement preservation | PASS, native checked |
| New exact-literal guard law (isolated copy only) | PASS, native checked |
| New ranked-wildcards result law (isolated copy only) | Inventory admitted; V0003 proof-model boundary |
| Actual matcher active inventory | FAIL, V0101 cross-package ScanInput context |
| Actual native hosted 1M × 5 | NOT RUN |

The smoke has 99 matches/1 intentional miss, zero errors and expected
digest `757c6386c51978194625bb1b23af171de328a2c292f792386e936e165a18ed04`;
the control reports exactly one error and unchanged actual digest.
The exact new matcher regressions exercise high-fanout UTF-8 literals,
a longer nonmatching token, literal-vs-wildcard preference, attached
prefix fallback, sparse/ranked class insertion in both orders, persistent
snapshots, lower-ID replacement and actual capture byte offsets.

The previous E0069 unknown `ScanInput` is reproducible on this pin.
Explicit imports of the real types produce V0101 because `ScanInput`
belongs to `ParserRuntime.Cursor` in the parser dependency, not the
target's own module/package. All seven provisional law bodies remain
unchanged and active; no assumption, surrogate type, or unsupported
classification was substituted. The new scalar group guard verified
only when the existing blockers were isolated in a disposable copy.
The new same-module concrete enum rank law binds, but the proof model
explicitly reports V0003 for `List<HoleClass>`; retain that full real
law under [qualified pending](../../lib/matcher/laws-pending/README.md)
with compiled regression coverage, tracked alongside the true cross-package
binding gap under [Bind M17 #41](https://github.com/snowdamiz/bind/issues/41).
Neither isolated verification qualifies the real inventory.

During a direct rank regression, the pinned compiler panicked in
`mesh-codegen/src/codegen/expr.rs:792` on `assert_eq` of a list of
enum/integer tuples. Isolated fixtures include even a literal singleton
tuple list and reproduce exit 101. The committed test checks every class,
rank, list length, duplicates and insertion order by element instead;
all pass. The independent codegen defect is preserved for upstream Mesh
follow-up, not represented as fixed by this Bind change.

### Reproduction and retained receipts

Directory `/tmp/bind-pr22-26acb0a0.Q4V7FL` contains the raw, unmodified
logs, actual binaries, exact baseline source archive, instrumenter,
replay scripts, generated bounded corpus and compiler-panic fixtures.
The original recovery receipt directory is untouched. Re-run the
diagnostic against the source commit and the read-only exact artifact
using the retained scripts (not part of the qualifying gate):

```sh
original=/tmp/bind-pr22-26acb0a0.Q4V7FL
receipt=$(mktemp -d /tmp/bind-matcher-profile-replay.XXXXXX)
cp -a "$original/." "$receipt/"
docker run --rm --network none --platform linux/amd64 \
  --memory 3g --cpus 2 -v "$PWD:/source:ro" \
  -v /tmp/bind-pin-26acb0a0.PMu7oI:/pin:ro -v "$receipt:/receipt" \
  bind-pr15-combined-runner:768c8edf bash /receipt/differential.sh
```

The scripts retain the original baseline source, generate only the
first 2,000 unchanged corpus rows, instrument disposable copies,
build with the exact compiler at optimization level 2, validate
the production output and independently compare identity/span vectors;
the uninstrumented replay uses the same generated slice and runner
limits. The receipt includes the original profile generator script
(`profile.sh`), exact final-build script, isolated law checks and actual
restacked baseline preservation script. Replay into the fresh copy
so the original raw evidence remains intact.

| Receipt | SHA-256 |
| --- | --- |
| baseline.log | `c88424710b8e0f9d5c2c830c7773f9d4360a3b2767df6941c679b4bbe643fe15` |
| differential.log | `92eb6e02f7ab65f72693d1f02127b803ebc2a923f56232f67830e6c89c9a8ed8` |
| profile-identity-baseline.log | `a64f6ba48eca6e8fcef0e402a8f3099035a945ca8a4bdceca454753283812114` |
| profile-identity-candidate.log | `72cbfaa2a9e6701ad7c77bc22498943d76b3177296545bbe3df626552677c88a` |
| final-check.log | `debc566fa8d6aa83b210de1d51ecd02a81e8a8cd487aa5076dcf29e6eb3a1a95` |
| exact-final-build.log | `0fc9091034cef680b83d4d48b647f30518334b7396bd151dd7280fd9cbe5e1cc` |
| preserve-gates.log | `4e13d288a1267b36fbaef00661552d35d945cd4c84798ebee8809c9bd32a4da3` |
| law-check.log | `6eaea16704a0b95f247961ac0c428d4ffb2cbbbd0477a3bfc6c0cb7d40728b3c` |
| codegen-repro.log | `6fb270feec92c113efb9823389014d289aebb149ae55ce43ff14d5d995f963ba` |
| exact optimized production binary | `92aa599deb99157367c0c797e186ead98ffa1bbdd5ddd8bd172a554c00d12c7a` |

Track-ownership simulation with the required exact `shared` label
passed; the recovered patch includes a protected workflow and the
independent Sol review is still required. No push/retarget/merge was
performed. Stop local resource use here (13 GiB available on the
host at final check); the current candidate is not a qualified
replacement for the native gate. Fresh independent review, real
inventory qualification and a native hosted 1M × 5 result on the
ordered exact pin are the remaining gates.

## Landed D19 / actual hosted tokenizer-law classification (2026-12-02)

**Native throughput is still unqualified.** The staged restack
`3798e98920d9db9ab4746b4b635468ebddaceb71` and diagnostic source
`4fa1d8dc847591b61e1986d0eef7635e90cea243` have exactly identical Git trees.
The diagnostic's first parent is actual landed D19 #68
`21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6`, whose tree equals the
staged #68 parent. The inherited Mesh gitlink is
`749fab8e1137305258015af2b7b7a27632bf06e3`; there is no task-owned pin change.

Actual hosted [run 46877617375, laws job 143448223474](https://github.com/snowdamiz/bind/actions/runs/46877617375/job/143448223474)
checked out that exact diagnostic source. It authenticated its exact-pin
laws-candidate toolchain artifact 15602510336 (download SHA-256
`e51888367da9cb217f3971faebfa2c8a267cbf2f21208fc8b0763f7a988905f4`,
all six component checksums passed), then invoked the nightly independent
law gate on the actual repository, not the upstream single-law fixture.

| Exact pre-move hosted diagnostic | Result |
| --- | --- |
| Actual matcher `--list --json` | PASS: 8 actual targets admitted |
| Seven actual provisional tokenizer targets | Individually unverified, genuine target-specific V0003 (checked signature/field model) |
| Existing exact-literal guard | Verified, native_second_checker; its digest matches prior evidence |
| Four existing scalar gate laws | Verified, native_second_checker; matching historical digests, independent replay matched |
| Overall nightly active gate | FAIL (exit 1 at matcher report); later packages and guard replay not completed |
| Trusted base preservation | NOT RUN in this diagnostic (`BASE_SHA` empty) |
| Actual strict isolated pending and post-move full active/preservation gates | NOT RUN |
| Current-pin compiled tests, optimized replay/smoke and native 1M × 5 | NOT RUN by this diagnostic |

All seven V0003 diagnostics match the bound requirement identities,
actual declaration/expected-body spans, and individual unsupported
reasons. They are not V0001/V0002/V0101, a false result, or an upstream
fixture verdict. The independently inspected prior history showed no
verified result for these seven. All five previously verified identities
were verified again with their original digests in this actual job.
The **only** law moves are the seven exact, byte-for-byte files to
[the executable pending root](../../lib/matcher/laws-pending/README.md#forward-tokenizer-model-boundaries-m17)
under D20; the actual five prior verified active requirements and five
existing pending declarations remain unchanged. The real source bodies,
contexts, matcher implementation, regression tests, gate harness and
threshold are not modified. The post-move hosted inventory must reproduce
the pre-move requirement digests and qualify the current pending root,
not infer proof from the move.

Raw job log: `/tmp/bind-pr22-749fab8e-hosted-law.EDRFTs/job-143448223474.log`, SHA-256
`8195ee45ce5390cdaa0e7f2a1d09c70c7515d4c865acf776f7937b73ee5cd963`. The full matcher inventory
and verdict are lines 858 and 868; seven matching diagnostic lines
are 860–866. The separate reconciliation JSON
(`/tmp/bind-pr22-749fab8e-hosted-law.EDRFTs/reconciliation.json`, SHA-256
`8b4a00f144b97d5b916d433604fbafb11959b5d32d64c85a84c0e38b9287996d`)
retains the exact target/access/signature/digest/file-span matches and
prior verified identities. The prior source/history audit
(`/tmp/bind-pr22-749fab8e-source.xbm1Eh/law-history-audit.md`, SHA-256
`5ee2fbef9f9c4f099b292e0930bc928d45be2e1760050adb384afbd54c5b6a05`)
and all original candidate receipts are retained.

**Required before integration:** fresh independent review, exact hosted
full active and trusted current landed-base preservation gate (56 trusted
requirements), independent proof export/replay including the guard, and
actual strict pending qualification for all twelve task pending
requirements (seven newly classified plus five existing; all repository
requirements still apply). Any digest/target disagreement, new proof
failure, or actual binding error remains blocking. Then run exact-pin
compiled tests, optimized smoke and corrupt-manifest controls and native
hosted Linux x86_64 production 1M × 5 under the original corpus,
affinity, and acceptance gate. The historical native 25,515.158
lines/core/s is still the only native baseline, below 50,000; no
translated or diagnostic result qualifies this threshold.

No compiler/container/install/new checkout or throughput execution was
performed locally for this classification, no forge mutation, and no
new performance result is claimed.

## Published #22 hosted results and pending context repair (2026-12-02)

Published head `ae400601ed5e3cdbc44d176d1fe5ddd971c96aa8` has the exact
independently reviewed `5331cd61017b8ababe112dc457025b54d321e420`
tree `7640a674e7a439bdf071b2baa6409eb75a7e271d`. Both hosted runs below
checked synthetic merge `3aba223e6d3fd87b76c027e05da64033d202820f`,
whose GitHub commit record names actual landed main
`21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6` as first parent and the
published head as second parent, with the same exact tree and
Mesh pin `749fab8e1137305258015af2b7b7a27632bf06e3`.

### Actual strict pending qualification

[Hosted laws job 143454731217, run 46879461927](https://github.com/snowdamiz/bind/actions/runs/46879461927/job/143454731217)
reached the actual strict pending-law gate after verifying 61 active
requirements. Its preservation input was the event's stale
`BASE_SHA=aab712f180573ddeb6b3069c210e7307252b2c0d`, not the synthetic
merge's actual first parent. The PR has since been refreshed to actual
main; current 56-requirement trusted preservation still needs a new
exact hosted run.

The authenticated [strict pending receipt artifact 15601807863](https://github.com/snowdamiz/bind/actions/runs/46879461927/artifacts/15601807863)
is 9,511 bytes, raw SHA-256
`fee87fe0d886efb9db8eac32bb9deeaf719a7a1ec5663c24177598d783170b96`.
Of 21 executable pending files, 19 files / 34 targets qualify as
unsupported and two files fail inventory; the job failed overall.
The actual isolated inventories and verdicts for **all seven relocated
tokenizer obligations** reproduce their original whole-file SHA-256,
target, access, requirement digest and V0003 reason, including exact
diagnostic spans in the new pending files. These match the
[pre-move bound identities](../../lib/matcher/laws-pending/README.md#forward-tokenizer-model-boundaries-m17)
and the retained history reconciliation. The existing rank obligation
also qualifies with its unchanged digest. No relocated obligation or
verified requirement needs a body change.

The two failed files have no target inventory or bound requirement
digest, not V0003; the artifact's source hashes match the exact
published files and original recovered law source:

| Pending file | Actual inventory error | Original source SHA-256 |
| --- | --- | --- |
| `evals/gates/loader/production/laws-pending/adapter.law` | E0069: `ProductionGate.step_from_text`, unknown `Step` | `5db7f398633317bc92fa6c2643475f40886f256f27485a98af655669eefb4318` |
| `evals/gates/loader/simple/laws-pending/selection.law` | E0069: `Matcher.prefer`, unknown `Match` | `26f08a4dbb3a089605163f283a3fdab148931a166e1bb0c281b06c13934c463a` |

The focused follow-up changes the invalid type selections into explicit
nominal contexts only. In the production package, `Matcher.Step` is
the real public sum in the directly declared path dependency
`bind-matcher`; its wildcard payload is public
`HoleClasses.HoleClass` in that dependency and both are imported
by the ordinary target module. In the simple package, public
`Matcher.Match` holds public `Winner` and `Fields`; the recursive
public `Fields` sum contains public `Value` and itself. Explicitly
select all four real declarations from the same target module.
The original private `field_classes` and `prefer` remain private
law targets, not new helper imports. Neither expected body calls a
private helper. No nominal visibility, dependency, target, signature,
expected expression, or regression changes.

The pinned compiler admits concrete public context selections with
explicit transitive field closure and checks recursive sum storage;
ordinary unused target imports are rejected. The edits are source-level
binding repairs, not a claim that the actual inventory or proof model
now succeeds. Re-run the four law targets in the two files under the
real strict isolated pending gate; record the first bound digests and
actual verdicts without presuming V0003. The body bytes after the import
headers are identical to the original files.

Raw laws job log:
`/tmp/bind-pr22-749fab8e-pending-hosted.IsKjwo/job.log`,
SHA-256 `a55b3b2e9e60c877ef4caa0308c77f0bbb5e6c244ae9899c8ad24f4e89a4d086`.
The authenticated archive, extracted JSONL, and exact reconciliation
are retained in the same receipt directory; reconciliation SHA-256
`c1186522d5494b1f888ac4fa48dc8183c49ec45820cc414faa9df4439755c9ff`.

### Named native matcher throughput gate — PASS on published source

[Native matcher throughput run 46879461868](https://github.com/snowdamiz/bind/actions/runs/46879461868)
completed successfully on the exact published head/synthetic merge and
recorded pin above. The authenticated production and simple receipts
were read and their five round summaries recomputed from the logged
match-region durations (within printed precision).

| Implementation | Median lines/core/s | Range lines/core/s | Gate |
| --- | ---: | ---: | --- |
| Production | 70,585.756 | 70,448.409–70,603.390 | PASS: 50,000 |
| Simple | 257,524.287 | 257,330.821–258,026.187 | Baseline-only; threshold pass |

Each side completed all five 1M-row native Linux x86_64 replays with
one parser thread, affinity to one allowed logical CPU and nice +10;
500 templates, seed 613021, 20 shards, 58,269,393 input bytes.
Every round had exactly 990,000 matches, 10,000 intentional misses,
zero errors and the historical expected digest
`4eeeb4849d7aff7ff2633037543a7dc153af2d464c76fe3ffdf6a8d70242a9ea`.
Both 100-row smokes and the corrupt-manifest negative controls passed.
The production match region lasted 14.163626–14.194785 seconds per
round; whole-child CPU time was 14.892–14.931 seconds and replay wall
time 14.910–14.949 seconds. The latter are consistent with a CPU-dominated
single-core replay, not a separate native routine profile. The earlier
translated diagnostic counts identified removed sibling and wildcard
candidate work at unchanged 17,056 visited states; they are not native
timing evidence or causal attribution.

This is the timed production matcher/adapter/capture result path,
**not** end-to-end loader storage throughput. The earlier native f805
median was 25,515.158 lines/core/s, below threshold; different pins
and source/host runs preclude attributing a speedup here. The named
current threshold passed on the exact measured published source.
There are no production .mpl, benchmark, corpus, test or threshold
changes in this context-only follow-up, but the receipt is not a new
run against the follow-up commit.

| Artifact | Raw downloaded SHA-256 | Extracted receipt SHA-256 |
| --- | --- | --- |
| [Production 15602657754](https://github.com/snowdamiz/bind/actions/runs/46879461868/artifacts/15602657754) | `fd06fc49240ef041f427ae50667b97db46070dbade0ea7c899581051c1ce97f6` | `3ac44eb0792bc40c114bfa81c0c8d810e32489c9cb8be00543af27ba4e903efb` |
| [Simple 15600678611](https://github.com/snowdamiz/bind/actions/runs/46879461868/artifacts/15600678611) | `88792b32c086e3965b915fa0796ce4c63de0184f31e7a7b54ede7ed00268b4c4` | `814f4104a48436030dfb26044b126e045b426a517975fa7b3fe20900cec6c293` |

The optimized production binary SHA-256 is
`b968c5ee4da5688c4dc80294be4df3f28722aa7f6f9b17726636b221a6caa0d3`;
the simple binary is
`08c2544614c8b8c5432c5fdfc8b7867ab8835f48368198699b78c95d5c43ab8d`.
Raw archives, extracted text and their reconciliation remain in
`/tmp/bind-pr22-749fab8e-pending-hosted.IsKjwo`.

Fresh independent review and actual full active/trusted preservation,
strict pending qualification and all required current-head checks remain
blocking. No proof or current-head qualification is inferred for the
two context repairs. No local compiler, container, installs, benchmark
run, or forge mutation was performed.

## Ordered published #22 and draft Mesh #80 dependency diagnosis (2026-12-02)

Current published #22 head `cf7b6797d625f6f1f06f4518b510bae47c23970c`
has the unchanged reviewed matcher/context source and the integrated
object-store base. The PR is retargeted to actual landed main
`a6cb60caeba8a5603b0090b4e31f6142b1166123` and remains draft.
The hosted synthetic head
`4eb71e5bf064b559b4f3225aa4fda82aad965292` has this published head as
second parent, and reviewed #23 R4 `d2d8c70963389fe2e9e7f329b39ad9285f32c13a`
as first parent. R4's tree is byte-identical to actual landed main;
the synthetic tree is identical to the published head
(`9ed753b0371610085d142b5697eed995b956a8bc`). The landed Mesh pin remains
`749fab8e1137305258015af2b7b7a27632bf06e3`.

### Two successful actual native gates on the landed pin

Both [run 46879461868](https://github.com/snowdamiz/bind/actions/runs/46879461868)
(published `ae400601`, synthetic `3aba223e`, documented above)
and [run 46882109104](https://github.com/snowdamiz/bind/actions/runs/46882109104)
(published `cf7b679`, synthetic `4eb71e5`) completed the named
production matcher native threshold successfully on Mesh 749.

| Published source / run | Production median lines/core/s | Range | Named threshold |
| --- | ---: | ---: | --- |
| `ae400601` / 46879461868 | 70,585.756 | 70,448.409–70,603.390 | PASS |
| `cf7b679` / 46882109104 | 70,367.152 | 70,022.526–70,429.301 | PASS |

The latest production and simple archives authenticate the tested
synthetic head and pin. All five measured one-million-row rounds
per side, 500 templates, 20 shards and 58,269,393 input bytes
preserve the historical exact digest
`4eeeb4849d7aff7ff2633037543a7dc153af2d464c76fe3ffdf6a8d70242a9ea`;
each reports 990,000 matches, 10,000 intentional misses, zero errors,
Linux x86_64, one parser thread, single allowed logical CPU
affinity and nice +10. Both 100-row smoke and corrupt-manifest
controls passed. Latest simple median is 269,616.955 lines/core/s
(range 269,285.080–272,774.638), baseline-only. Production whole-child
CPU was 14.905–14.999 seconds and replay wall 14.927–15.022 seconds.
Both runs have identical production and simple optimized binary
digests to the prior native receipts. No comparison is presented as
an isolated speedup, end-to-end loader rate, or new-pin measurement.

| Latest artifact | Raw SHA-256 |
| --- | --- |
| [Production 15603466753](https://github.com/snowdamiz/bind/actions/runs/46882109104/artifacts/15603466753) | `19dd3c073198050644e526aea7810cb26e8e931e04ee7973b6c7fb2f73b8f08b` |
| [Simple 15604011666](https://github.com/snowdamiz/bind/actions/runs/46882109104/artifacts/15604011666) | `10c2bbd983ee2b6dc287d9ae87afe14e52a942044a24b6876cc2e4060c9d5bf5` |

The latest extracted production receipt SHA-256 is
`de8d57ec890c0e0a68189d21efc5ec63255527800d988e6bfd650c910f1338c2`.
Both runs were independently checked against their archived manifests
and reported durations. This is the named timed matcher path, not a
live loader/storage qualification.

### Actual trusted landed-pin laws and the remaining binding failure

[Run 46882109277, laws job 143463976386](https://github.com/snowdamiz/bind/actions/runs/46882109277/job/143463976386)
authenticated both candidate and trusted Mesh 749 toolchains.
Its `BASE_SHA=d2d8c70963389fe2e9e7f329b39ad9285f32c13a` is the
reviewed #23 R4 tree identical to landed main. The raw trusted
inventory contains **63** identities; the actual 68 active verdicts
verified and preserve all 63 unchanged, with no requirement changes.
The new five active matcher/gate identities are also verified.
This is actual ordinary active/preservation evidence on the old
pin, not a trusted result on #80.

The [strict pending artifact 15603591378](https://github.com/snowdamiz/bind/actions/runs/46882109277/artifacts/15603591378)
has raw SHA-256
`91620e87d431216059cad1ce4928fcfe70b2da2a75a97060694d34906c2129de`.
Of 31 executable files, 30 files / 62 targets qualify as genuinely
unsupported. This includes the corrected production adapter and the
seven unchanged moved tokenizer obligations. The remaining actual
inventory failure is the simple matcher `prefer` law, V0101:
`Context import Value conflicts with type or constructor name Text`.
No bound digest or unsupported verdict exists for that law on 749;
the overall laws job failed. Its exact source SHA-256 is
`d93a404212df271bce89e7da9be6dd95f6dd9dd541973e83ca1dbc159c3a11e2`.

### Branch-only actual differential against draft Mesh #80

[Mesh #80](https://github.com/snowdamiz/mesh-lang/pull/80) is still
draft and unmerged at exact head
`0247d6baa0d62f03b7c1684b26f4bf7750fd00a6`.
The branch-only Bind candidate
`86945a1ec6415c3b9604873d37da5cf0c726a7c6`
has actual landed main `a6cb60c` and published #22 `cf7b679` as
its parents; its diff from the published tree is **only the Mesh
gitlink**. No real law, regression, matcher, or harness is altered.

[Branch-only run 46887248363](https://github.com/snowdamiz/bind/actions/runs/46887248363)
toolchain job 143481540476 and laws job
[143490738972](https://github.com/snowdamiz/bind/actions/runs/46887248363/job/143490738972)
passed. The latter's hosted artifact download verified exact draft
pin 0247d6ba and component checksums; toolchain artifact 15608718141
has download SHA-256
`377c9e0ddf7b2bd4ca41e0105270b0866bbe59a5743f58499a32070c3be6f42a`.
Only the small receipts were downloaded for this documentation audit.

The actual nightly active report contains the same 68 target/access/
requirement identities as the previously verified 749 active set,
all independently verified, with 68 project-matched independent
replay reports. **No trusted preservation baseline was supplied**
(`BASE_SHA` empty). The branch-only run was still in progress at
the inspected metadata; no conformance completion is inferred here.

The authenticated [strict pending artifact 15606599114](https://github.com/snowdamiz/bind/actions/runs/46887248363/artifacts/15606599114)
has raw SHA-256
`075711e09bccab39345f69dec61041118dfdf396f5cc5587dc2697abbd9d31b6`.
All **31 files / 63 targets** qualify as genuine target-specific
V0003, with zero gate errors. Reconciliation of each actual
inventory/verdict/diagnostic against the previous receipt proves
that the 62 existing admitted targets' source hashes, bound
identities and unsupported reasons are unchanged. The sole newly
bound target is:

| Field | Actual draft-compiler receipt |
| --- | --- |
| Target | Private `bind-loader-gate::Matcher.prefer/2` |
| Signature | `(Option<Match>, Option<Match>) -> Option<Match>` |
| Unchanged source SHA-256 | `d93a404212df271bce89e7da9be6dd95f6dd9dd541973e83ca1dbc159c3a11e2` |
| First bound requirement digest | `372c6daaa02f2652c33c794716188ad3aa21b7adbe2d3a7173302b95556155da` |
| Actual verdict | V0003, contextual proof model does not support checked signature type `Option<Match>` |

The exact prior V0101 and this now-bound V0003 refer to the same
law bytes and real declarations. This is evidence that the draft
upstream change resolves the actual last binding refusal without
weakening the obligation. It is not proof of the pending law.

Raw receipts and reconciliation live in
`/tmp/bind-pr22-mesh80-evidence.uhygeo`:
old laws log SHA-256
`31e38098bd76a6ad638a2f37e2dc719731648ca8a657669d95ac3dd14bc3998c`,
draft laws log SHA-256
`cca29207477967b2e7b19e13b39fad1ef635ecac1f071dd72db5b72656661c75`,
reconciliation JSON SHA-256
`5173a20d35c1353b64ad64c326fa715f88980a2790d011263fde004a8dde8ec4`.
Prior #22 raw receipts and source history remain intact.

**Integration hold:** no task-owned pin or source change is made by this
evidence-only continuation. Mesh #80 must first land and D19 qualify
the actual new upstream main. Restack on the resulting actual Bind
landed pin, use its trusted current base inventory, re-run full
active/preservation and strict pending gates (including the exact
prefer identity), mandatory native hosted 1M × 5 and applicable
current conformance/CI, and obtain fresh independent review.
The branch-only draft result is not trusted final preservation,
current-pin throughput, live qualification, or merge readiness.

## Staged D19 #69 after Mesh #80 landing (2026-12-02)

Mesh #80 has landed at upstream merge
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469` with the reviewed tree.
The exact staged, not-yet-landed Bind D19 #69 parent is
`08f2ab85ebfa0f5751a10885151e4513c97da0f9`, direct parent actual main
`a6cb60caeba8a5603b0090b4e31f6142b1166123`. The parent change is
gitlink-only. The #22 staging preserves published head
`cf7b6797d625f6f1f06f4518b510bae47c23970c` and evidence-only head
`c9545cd1fbdd53550f0ccfbacab408e4c7447486` in its ancestry. The only
difference from the latter's combined tree is this evidence note and
the inherited, not task-owned, Mesh gitlink; the previous reviewed task
delta is identical apart from evidence documentation.

The historical actual draft-compiler run at 0247d6ba above remains
diagnostic evidence, not qualification of the landed upstream merge
or staged #69. The staged parent's source inventory has 63 active
and 51 inherited pending declarations; combined #22 adds five active
and twelve pending, for 68 active and 63 pending. These counts match
the earlier actual receipts and current source enumeration, but
neither a new compiler inventory nor a new target verdict is claimed.

Wait for D19 #69 qualification and actual landing; then reconcile the
exact final integration head against the trusted current base,
preserve all 63 inherited active requirement identities and the prior
pending identities, and execute actual complete active/preservation,
strict pending, conformance and required hosted checks on the
inherited landed pin. Repeat the named native production 1M × 5
throughput and controls at the actual new pin; the two successful
749 runs remain historical named measurements. This local staging
does not establish new-pin throughput, live loader behavior, or merge
readiness. Fresh independent review is required.

No compiler/toolchain build, local submodule checkout, workload, or
forge operation was performed in this staging.
