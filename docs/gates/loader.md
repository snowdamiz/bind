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
