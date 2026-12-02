# T2.3.1 — native Drain recovery

**Latest evidence:** [causal premise audit and hosted comparison (2026-12-02)](#causal-premise-audit-and-hosted-comparison-2026-12-02). T2.3.1 remains **FAIL**. The [lexical-structure continuation](#lexical-structure-continuation-2026-12-02), [earlier exact-pin receipt](#local-exact-pin-receipt-2026-12-02), and R1 recovery receipt remain below.

**Historical R1 status: source and projection tests; not a green grouping gate.**
The standalone targets from [section 17](../plan/17-testing-evaluation.md#the-miner-comparison-decides-between-drain-and-brain)
are GA ≥ 0.85 and FGA ≥ 0.60 on the `mined` condition. There is no measured
current GA, FGA, PA or FTA from a compiled Mesh replay yet.

## Implementation and boundary

- `lib/miner/{miner,miner_match,miner_tokens}.mpl`, its package and tests are
  recovered from Bind `6459afa`, without Brain or the durable cluster/job
  integration (T2.3.2). The production lexer imports the separately recovered
  `bind-redact` lexer and IP classifier; no alternative masker is used.
- Historical fixed-width matching, typed masking (numbers, UUIDs, hex, IPs,
  timestamps, prefixed IDs, quotes, JSON), bounded head/tail routing, oldest-ID
  tie-break and one-span generalization are retained. Route changes prune old
  entries. Online `observe` and `observe_traced` hold at most 256 clusters,
  with at most two route references per cluster, 128 tokens per input, and
  a 4,096-byte message/scope bound. They retain the first 20 samples per
  cluster, now capped at 512 UTF-8 bytes without splitting a scalar.
  Oversized inputs get fresh singleton IDs, no retained routes or samples.
  The historical `restore_cluster`/`observe_restored` interface has an
  external retention owner (registry), not the online eviction policy.
- The production lexer now records original half-open UTF-8 byte offsets;
  the existing token/persisted representation and `observe` interface remain
  intact. `observe_traced` returns those offsets from the same scan used to
  assign the record. Whitespace follows the matcher/scorer Unicode
  White_Space set; comma, equals and the existing colon treatment remain
  native syntax. The lexer does not infer a mask by searching value text.
- R1 (#52): the current generator includes bracketed Apache dates, such
  as `[26/Nov/2026:14:38:27 +0000]`. The native lexer recognizes the
  whole date, including both brackets and the internal space, as one Time
  token. It checks the ASCII date/clock/offset grammar and field ranges,
  complete closing bracket and following token boundary; this is lexical
  masking, not calendar arithmetic. Non-date labels, malformed bracketed
  candidates and date-like prefixes attached to words do not become
  Time tokens. The unbracketed timestamp path is unchanged. Mask-off
  preserves the same half-open byte interval and its original literal.
- D20: active whitespace-width law, with String/Bytes and custom
  token/fit/collection contracts in [laws-pending](../../lib/miner/laws-pending/README.md)
  under [M17 #41](https://github.com/snowdamiz/bind/issues/41). The R1
  timestamp result law and strengthened trace projection law specify
  actual original byte offsets, ordered nonoverlap, UTF-8 boundaries,
  non-whitespace coverage and exact mask-off text, with explicit
  scanner-state preconditions and separate inductive obligations. No
  active law was moved out of verification. The pending definitions are
  candidate contracts, not newly observed checker classifications;
  parent integration must use the actual pinned checker.

## Native replay and evidence isolation

`evals/grouping/drain/main.mpl` invokes the real production
`Miner.observe_traced`; it has no generator, truth, call-site index, registry
or Brain dependency. `native_drain.py` handles only observed formatters and
lossless score projection. The Python reference Drain in #40 is unchanged
and is not imported or called by this native path. The #40 fixtures,
generator, truth and scorer remain authoritative.

The replay sends one NDJSON object with `id`, `body`, `scope` per record.
The ID is the original JSON string/int encoded as an opaque JSON spelling
inside a transport string, avoiding Int64 truncation and preserving
`1` versus `"1"`. The native adapter echoes it; it does not route or fit on
the ID. A native output row contains `id`, `group`, `count`, `tracked`,
`pattern` (typed tokens), and `spans` (each observed token's UTF-8 byte
interval). It emits every cluster revision before the next record can
evict it. The evaluator records the latest revision per cluster ID,
including evicted clusters and singleton rejections, and uses that
**final pattern** for every assigned member, not its provisional template.
Cluster IDs are never reused by a replay.

Fixed-width final patterns map positionally onto observed native spans.
A final span maps across the contiguous middle between the final prefix
and suffix on that member. All non-literal kinds are projected as dynamic;
a literal spelling `<*>` remains literal. The scorer's token stream is
recomputed from the original raw body (using #40's `TOKEN`), and **each
observed token intersecting a dynamic byte interval becomes null**. Thus
multi-token timestamps, quoted strings, JSON containing comma/equals,
joined units, escaped JSON strings and Unicode whitespace are scored at
their observed token boundaries. Native rejection projects a wildcard
across the entire observed message, not a one-token synthetic body.
Missing/duplicate/extra IDs, invalid spans, out-of-order cluster revision
counts, reuse of an untracked singleton cluster ID (even if revision
counts are contiguous), or an impossible final alignment/literal
conflict fail replay.

Formatter handling uses no source or truth metadata:

- Bare messages have a common message scope. Recognized timestamp/level
  prefixes are stripped for clustering, with both timestamp and severity
  projected as dynamic on the original input.
- Pino JSON is scanned as ordered top-level members, preserving duplicate
  keys and raw byte ranges. Time, level, pid and payload values are dynamic;
  the first hostname is literal per #40's envelope. The conventional last
  string `msg` is decoded for clustering, independent of level, pid or
  payload-key differences. Every decoded message byte maps to its exact raw
  JSON spelling, including escapes and surrogate pairs. No re-rendered
  template is compared to the raw scorer tokens.
- A top-level bare/prefix object, or Pino without a string `msg`, has no
  message template. Its scope consists of the sorted observed payload
  keys and its native message is empty. Pino metadata is excluded from the
  object shape; duplicate metadata-named payload keys remain payload keys.
  Value spans are dynamic, including nested JSON values, with no
  values used for grouping. Message and object scopes are disjoint.

This is observed formatter handling, not a production loader/registry
integration. A standalone JSON text message is indistinguishable from an
object-only log; likewise an object-only Pino payload with a string
`msg` can be ambiguous. The adapter uses the observable conventions above,
never oracle metadata to resolve ambiguity. Mask-off retains the same
native lexical boundaries and disables native class masking only;
formatter/object projection is unchanged. This miner supports only one
variable-width span, and may split opaque or changing leading-token
messages, or merge similar shapes. These are limitations for the real gate
to measure, not reasons to adjust the scorer.

## Evidence

Focused R1 checks on the modified working source:

```sh
python3 -B -m unittest evals.grouping.test_native_drain -v
python3 -B -m unittest evals.grouping.test_grouping -v
```

**11 native-adapter unit tests passed, 6 skipped** (the latter require
`BIND_DRAIN_BINARY`); **34 canonical grouping tests passed**.
The unit tests exercise byte projection, Pino duplicates/escapes, prefix
metadata, object-only scopes, final span expansion, ID isolation and
validation including rejected-singleton ID reuse in either direction.
These tests supply explicit trace fixtures, not a Python miner or a
substitute grouping run. The six native integration tests cover
real final generalization, eviction, non-reuse, typed and variable-width
masking, bracketed Apache grouping/projection across all three profiles,
mask-off and malformed controls, oversized singletons, and formatter/object
paths. Three new Mesh test definitions cover exact bracketed byte spans
and grouping, negative malformed cases, and trace coverage in both mask
modes. These native tests must run against the hosted toolchain.

A separate static check of the extracted new regex in Python matched
all 1,008 bracketed spellings in 3,000 seeded (`1729`) calls to the
unchanged canonical time value generator and rejected all 11 malformed
Mesh-test candidate strings. Python AST parsing of the three native
adapter/gate/test files also succeeded. Neither static check exercises
Mesh's regex engine, scanner, or compiler.

`command -v meshc` found no executable in this implementation workspace.
The earlier recovery receipt recorded the uninitialized historical
local Mesh gitlink `61f423a8a32eff8ab929df84c10411b17e5ff088`; this is
not the current qualification pin. The documented recovery target is
`f8050490b4c5729505fa6028deaa2dd2607fb789` (see
[current toolchain target](clickhouse-insert.md)),
subject to the actual integrated PR's recorded gitlink. R1 did not
independently inspect that gitlink or run a compiler. No compile,
compiled regression, law verification or current native benchmark run
was performed here.

Historical reference only: [`6459afa:docs/gates/miner.md`](https://github.com/snowdamiz/bind/blob/6459afa/docs/gates/miner.md)
reports median GA 0.9770 / FGA 0.9032 for an earlier 1,000-line,
15-template generator with five shuffles, and a 10,000-line Pino FGA
0.5909. That was a different generator/scorer/replay interface from #40
and is not evidence for the current targets. #40's own
[Python reference report](../../evals/grouping/REPORT.md) is also not a
native Drain result.

## Hosted qualification command

On a hosted runner with the separately recovered `lib/redact` and the
compiler/runtime built from the actual integrated Bind revision's recorded
Mesh gitlink, set `MESHC`, `MESH_RT_LIB_PATH` and
`MESH_TEST_RT_LIB_PATH` to absolute paths in that matching verified
toolchain artifact. Record its source pin and compiler/runtime artifact
hashes in the hosted receipt; reject a
historical or mismatching compiler. From the repo root, execute in the
disposable hosted fork, not the live checkout:

```sh
t3 fork-exec -- bash -lc '
  set -euo pipefail
  meshc_bin="${MESHC:?set the pin-qualified meshc path}"
  export MESH_RT_LIB_PATH="${MESH_RT_LIB_PATH:?set the matching runtime path}"
  export MESH_TEST_RT_LIB_PATH="${MESH_TEST_RT_LIB_PATH:?set the matching test runtime path}"
  pin=$(git rev-parse HEAD:vendor/mesh)
  version=$("$meshc_bin" --version)
  printf "Recorded Mesh pin: %s\nCompiler: %s\n" "$pin" "$version"
  case "$version" in *"$pin"*) ;; *) echo "Mesh pin mismatch" >&2; exit 1 ;; esac
  scratch=$(mktemp -d)
  trap '\''find "$scratch" -depth -delete'\'' EXIT
  "$meshc_bin" test lib/miner
  (cd lib/miner && "$meshc_bin" verify . --json)
  "$meshc_bin" build evals/grouping/drain --opt-level 2 --output "$scratch/bind-drain"
  BIND_DRAIN_BINARY="$scratch/bind-drain" python3 -B -m unittest evals.grouping.test_native_drain -v
  python3 -B -m evals.grouping.native_gate --binary "$scratch/bind-drain" --check-targets
'
```

The last command generates the #40 default seed 1729, 4,000 logical
lines per profile, and scores the actual native predictions against the
unchanged scorer for `mined/bare`, `mined/pino`, `mined/prefix`. It
prints each complete metric/count record and exits nonzero if either
standalone target misses on any profile. It does not impose PA/FTA floors
at this miner-only stage. For diagnostic replay, add `--out <scratch-dir>`
to save predictions and scores; copy large artifacts to hosted storage
before ending the fork. Repeated `--shuffle-seed N`, `--profile`, and
`--no-mask` are available without changing generator values. Example
separate input-only replay:

```sh
python3 -B -m evals.grouping generate --out "$scratch/corpus"
python3 -B -m evals.grouping.native_drain --binary "$scratch/bind-drain" \
  --profile pino --input "$scratch/corpus/mined-pino.jsonl" > "$scratch/predictions.jsonl"
python3 -B -m evals.grouping score --variant mined/pino \
  --truth "$scratch/corpus/truth.jsonl" --predictions "$scratch/predictions.jsonl"
```

Remaining work: confirm actual PR pin, classify the pending law candidates
using the pinned verifier, run Mesh compile/test/laws, actual native
projection integration tests, and a current-corpus native metric run.
Record the observed scores and compiler evidence before marking T2.3.1
done. T2.3.2 (durable samples/jobs), T2.6.4 (Brain and its comparison), and
the production loader are separate tasks.


## Local exact-pin receipt (2026-12-02)

**FAIL — T2.3.1 remains open.** The compiled candidate reaches the
standalone GA target on all three mined profiles, not the FGA target.
The active law and executable pending-law gates also remain red.

### Integration and compiler identity

- Original PR #52 head: `26e0cfaa4a6de0c57f01652cbdeb463bc6cf3bea`.
- Local integration: `3cb586fc2659c2554cc7b9a44373ac369c773221`,
  with the original PR head and landed main
  `50405c24ca072d88ed21a1c09cfc2124dce06d62` as its two parents.
- Qualified implementation source:
  `418b237bf8fb2e2884f6dc3d6bf288022e33de00`.
  This receipt is a subsequent documentation-only change.
- Recorded Mesh gitlink and actual `meshc --version` identify
  `768c8edf54514d732982a986853ab7a8d55eeb86` (0.1.13).
  Verified every entry in the shared artifact
  `/tmp/bind-pin-768c8edf.t7HxLL/SHA256SUMS` before use.
  Compiler SHA-256:
  `ec07710cfa47e1049e86e6238bba3ba2193cc1b4623d77e7d963faf4e91fd33b`.
  Normal and test runtime SHA-256:
  `c13cd0a4e2e01e3139eeaaaaa929dfc6988d1ec1e33f160e48cd56de207f8dcb`,
  `95d890984f0fb19ad26a5192fc272038dea24fbb78cb52984ecfc00df80bd95f`.
  Scored executable SHA-256:
  `92a42a257c127f1c55a7b3baac76c14de42d6ec643b524dbc343af332baf7ed6`.
- Local Linux/amd64 disposable container, existing
  `bind-pr15-combined-runner:768c8edf` image, Python 3.12.3,
  no network, two CPUs/4 GiB; no duplicate toolchain source build or
  live service. Build and checks ran sequentially.

The integrated redaction package, current main law workflow, pending-law
gate and self-tests, Makefile, and authoritative #40 generator/scorer are
unchanged relative to landed main. The original Drain workflow and all
historical receipts remain. The local track check passes with simulated
`shared` (structuring plus evaluation); the protected workflow path still
requires independent review. No forge publication, merge or CI run was made.

The initial integrated runtime passed 20 Mesh tests but had a raw Pino
expected-token mismatch (the canonical scorer includes the leading brace).
It scored GA 0.58775, FGA 0.1141141141, PA 0.791, FTA 0.1081081081,
305 produced and 19 exact groups per profile. The two implementation
fixes permit a two-word label and explicit terminal delimiter to anchor a
free-text span, and split a colon-joined decimal candidate after an
ASCII letter or underscore before ordinary numeric/unit masking.
The latter must not split malformed bracketed timestamps at their numeric
clock colons. They preserve the one-span representation, existing
assignment/route/cap constraints, original byte provenance, and mask-off
lexical boundaries. New compiled tests cover both fixes and exact
token identity. Pino's erroneous assertion now expects the actual
raw scorer token; no scorer change. Formatting was applied with the
same pinned compiler.

### Measured default canonical corpus

The initial and final runs use the actual production
`Miner.observe_traced` with class masking on, no registry input, and a
fresh miner per profile. Seed 1729, default arrival order; 4,000 records
per profile, 28 templates, 30/30 emitting CallSites, 5,029 hole values,
101/101 injected and observed next-literal collisions (731 eligible).
All eight generated variants, CallSites, manifest and truth are
byte-identical to generation in a separate archive of merged #40
`a58fd8cd30318edcd73df8a514fc3721a6f81c73`; the canonical generators,
fixtures, tokenization, metric implementation, reference implementation
and tests are identical Git blobs. Full distribution retained.

| Profile | GA (≥ .85) | FGA (≥ .60) | PA | FTA | Produced / exact groups | Exact templates |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| mined/bare | 0.8605 | 0.1944444444 | 0.8595 | 0.1851851852 | 188 / 21 | 20 |
| mined/pino | 0.8605 | 0.1944444444 | 0.8595 | 0.1851851852 | 188 / 21 | 20 |
| mined/prefix | 0.8605 | 0.1944444444 | 0.8595 | 0.1851851852 | 188 / 21 | 20 |

Each profile: 3,442 correct grouping lines, 3,438 correct parsing lines.
The named gate exited 1 on both repeats, with byte-identical prediction
and score output directories. The independent `native_drain` replay of the
emitted #40 files has the identical 4,000 JSON prediction objects in the
same order per profile (JSON whitespace differs), and the unchanged
`evals.grouping score` independently returns the same complete metric
record. Input rows contain only `id` and `body`; unique predicted IDs,
input IDs, and truth IDs agree exactly. No missing, duplicate, unexpected
or failed native records. All native regressions ran (no skips).

Canonical file SHA-256 values:

| File | SHA-256 |
| --- | --- |
| manifest.json | 362aaf06691dda3e71873c3888c8328cbbfd067225206842aee8b3b745308f85 |
| truth.jsonl | c8a3a06baba91ad46bdaab0c19a7407299a75dd67be6b33df5f1db401fbfee08 |
| mined-bare.jsonl | 6a9c032e9fd5c0730ed3b0e908e5dfc227b6ead8a71c25b5f06b88dbaa1e8769 |
| mined-pino.jsonl | 3945c8dbcd0da5b0e1f66df36209ea5b817c5c598847cee0058fbfb39384a910 |
| mined-prefix.jsonl | b65f073c924a5661accc4277000d4fe375556ac8b1de21fffd4e5f9a1feff986 |

This is a deterministic accuracy qualification, not a throughput,
latency or five-shuffle Drain/Brain comparison. No performance claim.

**FGA failure analysis (truth used only after prediction):**
the 145 all-variable opaque lines split into 104 pure predicted groups.
The 127 stopped-worker and 40 started-worker lines split into 20 and 18
groups, respectively, with cross-template merges. The 93 embedded-value
lines split into 25 groups; 57 failed-order lines split into 17.
The 53 paid and 43 refunded order lines merge into one group.
Even if all other 27 groups were made exactly correct while the 104
opaque groups remain, FGA would be only (54 / (131 + 28) approx 0.340).
This is not an intrinsic upper bound for a different miner, but shows
why incremental fixes to the non-opaque anchors alone cannot meet the
target. The fully opaque shape has no static anchor; collapsing all
arbitrary literal text into one group would lack evidence and risk
merging unrelated logs. Further miner algorithm work is needed, not a
narrower distribution or an altered acceptance threshold.

### Actual compiled tests and laws

| Check | Outcome |
| --- | --- |
| `meshc fmt --check lib/miner`, replay package formatting | PASS |
| `meshc test lib/miner` | 23 passed |
| `meshc build evals/grouping/drain --opt-level 2` | PASS |
| Canonical and native replay Python suites, compiled binary supplied | 51 passed; no skips |
| `meshc verify` on landed redaction package | PASS |
| `meshc verify . --list --json` in miner | PASS; active `whitespace_width/3` |
| `meshc verify . --json` in miner | FAIL, V0003: implementation in `whitespace_width`: unsupported explicit return |
| Unchanged pending-law gate self-tests on Linux | 24 passed |
| Unchanged pending-law gate reading committed source | FAIL, 8/10 files qualify as unsupported; 2 inventory errors |
| Full default native score gate | FAIL, all profiles miss FGA |

An initial macOS direct run of the pending gate's self-tests failed its
temporary-root spelling comparison; the actual Linux CI-style retry
passed all 24. No gate code was modified.

The original active scalar law is retained byte-for-byte; the implementation
was not rewritten merely to satisfy the verifier. The pending gate
independently binds and examines each committed file:

- `sample.law`: target-specific V0003, automatic result laws require
  Int/Bool, found `(String) -> String`.
- `token-identity.law`: named `same_token_fields/6`, bound to the actual
  `same_token` predicate and both outcomes for all Token field values.
  Target-specific V0003: helper `same_token` missing checked source
  owner for kernel model type `String`. No proof established.
- `patterns.law`: E0069, unknown `Fit` in the first remaining result law.
  Isolating every prior result-law body unchanged in disposable copies
  found E0069 for `first_route`, `fit`, `apply_fit`, `routes_for`,
  `tokenize_with_masking` (unknown `Token`), and `prefer`
  (unknown `Fit`). These are binding failures, not unsupported verdicts.
- `timestamps.law`: E0069, unknown `Input` in the private
  `bracketed_apache_end` contract. Same classification.
- All six landed redaction/registry-slots pending files qualify with
  their own actual V0003 diagnostics.

The two invalid binding files remain visible to the strict failing gate;
they are not classified as qualified unsupported, omitted, or relabeled
as successful proof. The nominal-context and collection-model gaps
remain under M17 (upstream stage #78 pending); the current contextual
result-law binder only admits limited target-local scalar nominal layouts,
not these imported String/List/Bytes-bearing types. No upstream PR was
opened, modified, or polled.

### Reproduction and retained raw evidence

From the local implementation commit above, extract an isolated source
archive. Run in Linux/amd64 with the shared exact-pin toolchain (mounted
read-only as `/pin`) and a writable receipt directory:

```sh
(cd /pin && sha256sum -c SHA256SUMS)
export MESH_RT_LIB_PATH=/pin/lib/libmesh_rt.a
export MESH_TEST_RT_LIB_PATH=/pin/lib/libmesh_test_rt.a
/pin/bin/meshc --version
/pin/bin/meshc fmt --check lib/miner
/pin/bin/meshc fmt --check evals/grouping/drain
/pin/bin/meshc test lib/miner
(cd lib/miner && /pin/bin/meshc verify . --list --json)
(cd lib/miner && /pin/bin/meshc verify . --json) # exit 1 retained
(cd lib/redact && /pin/bin/meshc verify . --json)
/pin/bin/meshc build evals/grouping/drain --opt-level 2 --output /receipt/final-drain
BIND_DRAIN_BINARY=/receipt/final-drain python3 -B -m unittest \
  evals.grouping.test_native_drain evals.grouping.test_grouping -v
python3 -B -m evals.grouping.native_gate --binary /receipt/final-drain \
  --check-targets --out /receipt/final-scores # exit 1 retained
python3 -B -m evals.grouping generate --out /receipt/candidate-corpus
for profile in bare pino prefix; do
  python3 -B -m evals.grouping.native_drain --binary /receipt/final-drain \
    --profile "$profile" --input "/receipt/candidate-corpus/mined-$profile.jsonl" \
    > "/receipt/external-replay-$profile.jsonl"
  python3 -B -m evals.grouping score --variant "mined/$profile" \
    --truth /receipt/candidate-corpus/truth.jsonl \
    --predictions "/receipt/final-scores/drain-$profile-shuffle-None-mask-True.predictions.jsonl"
done
```

Run the unmodified committed-source pending gate from a real Git
checkout of the implementation commit, not the source archive:

```sh
python3 -B scripts/ci/test-pending-laws.py
python3 -B scripts/ci/check-pending-laws.py --root . --meshc /pin/bin/meshc
# Expected exit 1; two invalid inventories, all other files V0003.
```

Local raw receipt directory (host): `/tmp/bind-pr52-drain.6AKskd`.
`final-run.log`, `final-pending.jsonl`, `work-and-score-identity.log`,
`canonical-corpus-sha256.txt`, `final-scores/`, and initial
`run.log` preserve actual diagnostics, all predictions, independent
scores and pre-fix observations. SHA-256:

- `final-run.log`: `5e29ccb91e3e0bc2413958ee9f48a47dc2a795d8e1870d8fe98d6ce9f4dfcb5e`
- `final-pending.jsonl`: `358366f75748cbbb70df432072a002fe0ee3c5348e9ba6a86266ea200716f7e4`
- `work-and-score-identity.log`: `f362ccbc082ceaab0bad8fc76468ddbf1ed13e43090f93ce04d02aaf96fb173e`
- `final-scores/scores.jsonl`: `09dcfe70c779af4deda195c2f0f45c37e4acc45809f01d10c5eceec0fd71fa31`

This is local unpublished evidence only. No Brain or durable cluster/job
changes; no real customer logs or live services. Retain the original
T2.3.1 targets and require qualified laws and independent review before
publication or merge. No task checkbox changed.


## Lexical-structure continuation (2026-12-02)

**FAIL — improved grouping, not T2.3.1 qualification.** GA passes;
FGA and the previously identified law blockers remain. These are
local, unpublished observations, not hosted CI evidence.

### Exact source and limits

The earlier local branch `t3/pr52-drain-50405c2-local` still points at
`4cc4a0478a49e449b35f9b61f6624fd7b91d941b`; its raw receipts were not
modified. A separate branch
`t3/pr52-drain-284e8485-lexical-local` starts at actual main
`57a29987b7f7c0fbeffe8a441c89d424316bdf81`. The prior candidate's
changes were cherry-picked, not merged or pushed. Baseline
`668e1a0f198143ed1eba4eb64915630280928dc4` reproduces the previous
scores on the new pin. Qualified implementation source:
`867789638e449abc17943a1bb03bd651be946c1c`.
This receipt is a documentation-only follow-up.

The read-only shared artifact path from
`/tmp/bind-pin-284e848-handoff` is
`/tmp/bind-pin-284e848.5hQW9U` with gitlink/actual compiler
`284e8485a86bb2f172521bd54f7b6b5b37135090` (Mesh 0.1.13). All
SHA256SUMS entries passed verification. Compiler SHA-256:
`904249e942618a122c226467432c54fbc90bb4924cd12b0c55fd445ecd3256a9`.
Normal/test runtime hashes are identical to the earlier receipt.
Scored final ELF SHA-256:
`8e6b0c12927f82d8e1a6ed78c1ded7567e6722fed2112a88291099f1fa6e6664`.
Baseline ELF SHA-256:
`6596359ee6aed230e2cc7db23dfa47046a8326cb555801d0e58f114100bf020c`.

All builds were only the focused native miner test/replay packages
using the already-local Linux/amd64 image
`bind-pr15-combined-runner:768c8edf`, 2 CPUs, 4 GiB, no network.
No new images, compiler source builds, production service, customer
logs, or other downstream branch edits. Host free space was checked
before every build and gate; it fluctuated from about 20 GiB initially
to 10–13 GiB at completion, so exploration was stopped without any
cleanup of the user's data or other workloads.

### Production behavior implemented

The fixed-depth routes, project/scope separation, 256-cluster limit,
two route references, 20 bounded samples, one Span token, body/token
caps, creation-order tie break, and original UTF-8 provenance are
unchanged. No vocabulary, dictionary, cross-project evidence, input
IDs, labels, or new persisted state is introduced; matching only sees
the existing scrubbed Token lists. Class masking is unchanged.

- A retained Span aligns its fixed prefix from the left and fixed
  suffix from the right, including previously established Wildcard
  slots. It cannot move across a retained literal, become two spans,
  or absorb a new adjacent literal from an existing fixed wildcard
  merely because of a new disagreement.
- A separately evidenced fixed-width value can vary outside the
  variable-width gap: an interior value before a shared terminal
  delimiter/label, or a right-aligned final value after two matching
  literal positions and a matching leading word. The ordinary
  adjacency, nonempty gap, assignment and anchor checks still apply.
  The right-aligned final pattern generalizes its fixed suffix against
  the same positions of each observation, not by searching for value
  strings. Repeated anchor-looking text in the gap is covered by a
  compiled native replay regression.
- Different recognized classes at the head can use the existing
  scoped two-word suffix route when both provide positive evidence
  of a value, including an established span followed by a newly
  class-masked token. Arbitrary untyped leading words still need the
  prior stronger three-literal suffix evidence.
- Protect literals between recognized value slots. An otherwise
  compatible fixed-width message differing only in its last literal
  must have a preceding delimiter or at least two matching literal
  positions and a recognized/established value elsewhere. Identical
  plain prefixes or a single common word and a masked token are
  insufficient evidence of an untyped terminal value.

The last rule was tested independently of corpus labels. On two
explicit synthetic inputs `391 queue drained` and
`655 queue halted`, the intermediate structural binary assigned
both group 1 and masked both status words. A blanket terminal guard
split them correctly but its rule also rejected a terminal value
following an otherwise compatible typed and literal prefix. Its
measured canonical default GA/FGA were 0.85100/0.16327. The final observed-evidence
rule both splits the status witness (IDs 1 and 2, literal statuses)
and passes the independent structured positive control and all
existing controls. Both experimental binaries/results retained;
only the final behavior committed. No corpus label was used to select
individual lexical terms or modify the generator. This is a conservative
heuristic, not a semantic guarantee that all equally shaped static
messages can be distinguished.

### Actual bounded scores

All three `mined/{bare,pino,prefix}` profiles were run separately
with a fresh production miner, masking on, exactly 4,000 inputs
each and no truth in the miner. On each order the scores agreed
across profiles. The alternative arrival order uses shuffle seed
3109 with the same generated values; it is one additional order,
not the five-shuffle comparison or a throughput measurement.

| Order | Implementation | GA (≥ .85) | FGA (≥ .60) | PA | FTA | Groups / exact | Exact templates |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Default | Prior candidate, current pin | .86050 | .194444 | .85950 | .185185 | 188 / 21 | 20 |
| Default | Final candidate | .88450 | .209524 | .87275 | .200000 | 182 / 22 | 21 |
| 3109 | Prior candidate, current pin | .86050 | .198113 | .86425 | .188679 | 184 / 21 | 20 |
| 3109 | Final candidate | .90850 | .227488 | .89675 | .218009 | 183 / 24 | 23 |

The target gate exited 1 on all runs. Repeat of the final default
run is byte-identical for scores and all three prediction files.
Final default: 3,538 correctly grouped and 3,491 correctly parsed
lines/profile; reordered: 3,634 and 3,587 respectively.

The merged #40 source archive at
`a58fd8cd30318edcd73df8a514fc3721a6f81c73` generated all eight
variants, manifest and truth byte-identical to the integrated
candidate (seed 1729, 28 templates, 30/30 CallSites, 5,029 hole
values, all 101 collisions retained). Canonical truth SHA-256
`c8a3a06baba91ad46bdaab0c19a7407299a75dd67be6b33df5f1db401fbfee08`
and other file hashes match the previous receipt. The shipped
generator, scorer, fixtures, tokenizer and canonical tests are
identical Git blobs. Only the new native regression file changes.

An independent native replay of each emitted canonical input file
produced the same 4,000 ordered prediction objects as the gate,
including exact ID membership (no missing/duplicate/extra cases).
The unchanged external scorer returned identical complete metric
records. The inputs expose only ID/body, and the adapter uses the ID
only for record correspondence. The score path consumes actual
final emitted cluster revisions and exact raw byte spans. No errors
or skipped native regressions.

### Remaining root fragmentation (post-hoc truth audit)

The default final opaque template's 145 anchorless lines occupy
119 pure clusters (104 in the previous candidate). Fewer unrelated
short static words are swallowed as a variable suffix. Despite
that, other produced groups fell from 84 to 63; the two-variable
embedded and terminal-label shapes now group correctly in default
order. Two untyped leading-word shapes still split (20 and 18
pure groups); one other state shape splits into two, and a paid/
refunded pair remains merged. The latter figures are post-hoc
diagnosis, not algorithm inputs.

Conditional ceiling if the 119 opaque clusters remain and all
27 other ground-truth templates become exact:
`FGA = 54 / (119 + 27 + 28) = 0.31034`. With 27 exact groups,
.60 requires at most 62 produced groups; the 119 pure opaque
clusters alone exceed that. This is not an intrinsic upper bound
for all miners. It demonstrates why solely improving the anchored
routes cannot qualify the fixed target.

An anchorless value-only template and multiple unrelated static
messages can yield the very same scrubbed text stream with the
same formatter/schema. A consumer that sees only that stream
cannot establish which generating partition is correct. Treating
all arbitrary words or prose as a single rest-hole cluster would
merge the latter case and violate the negative controls. The
miner conservatively retains such evidence-poor clusters for the
existing §6 singleton/deferred review policy; no new durable
workflow is introduced. Further progress needs additional
sound observed evidence or a separately reviewed approach to
the inherently ambiguous cases, not weakening the metric.

### Compiled and law qualification

- 29/29 Mesh regressions, including every preceding test, pass;
  52/52 canonical/native replay Python tests pass, no skips.
- Exact-pin formatting passes; native build succeeds.
- New active laws `extra_slot_evidence`,
  `headless_anchor_floor`, `terminal_slot_evidence` each report
  `verified` with `native_checked` assurance. The existing
  `whitespace_width/3` requirement digest is unchanged and its
  actual verdict remains V0003 (unsupported explicit return);
  active law gate exits 1. No proof claim for collection alignment.
- Pending-law gate self-tests: 24/24 on Linux. The unchanged strict
  gate was rerun on the committed implementation: **9/11**
  executable files qualified with actual V0003 (including miner
  `sample.law` and `token-identity.law`); `patterns.law`
  fails inventory E0069 unknown Fit; `timestamps.law` fails
  E0069 unknown Input. No V0002 was relabeled, no active law moved.
  The known M17 stage at 26acb0a0 is not the recorded D19 pin and
  was not tested or claimed as resolving these failures.
- Current main's redaction, global law workflow and pending gate
  are byte-identical. Local ownership check passes with simulated
  `shared`; protected path review and hosted checks remain.

The first sealed pending-gate rerun encountered a concurrent shared Git
configuration read failure. The receipt retains that failure; the
successful diagnostic rerun used a disposable Git directory containing
the exact commit object (verified by its SHA), with root and object
database access read-only. The unmodified committed-source gate
materialized the exact blobs itself, checked the same pin and returned
the explicit binding failures above.

### Reproduce/raw artifacts

Use the exact implementation commit and read-only artifact above
with the existing image. The commands from the preceding receipt
are unchanged; additionally run
`python3 -B -m evals.grouping.native_gate --binary /receipt/sealed-drain --shuffle-seed 3109 --check-targets --out /receipt/sealed-shuffle`
on each source-built replay executable, then independent
`native_drain` and `score` on the emitted #40 inputs.

Local receipts: `/tmp/bind-pr52-lexical.FcGeqD`.
The default and reordered baseline/final prediction files,
independent scores, initial structural and blanket-guard variants,
the positive/negative witness, exact compiler reports, and the
separately generated canonical corpus are all retained there.
Principal SHA-256 receipts:

| File | SHA-256 |
| --- | --- |
| sealed-run.log | 7692ad894977e92684f86e80b9abfb8206f763c88154e3b0309c355892590d50 |
| sealed-scores/scores.jsonl | 57a4bf0ff3d123d7c38fb4204cb37e5d6670f2cd96039c80c3584b2676133ef1 |
| sealed-shuffle/scores.jsonl | d84823aca6e31bd667632ed69a62959d5191be04f320e2612b7957ec0710e06f |
| sealed-work-identity.log | df36ab369b8f50c43ffa0ba57c2142aa68157fadd339224ef70e68453a241561 |
| sealed-law-verdict.json | b633096286770a3c3afd8056ed0ff1bcaa1c4914e931c1091d63c24cdc0de847 |
| sealed-pending-retry.jsonl | 6c6be55b64248f6bbd2dbe4f971c47937d6d13120051afd5906bbebf8d16bab4 |

No remote publication or merge. No target, corpus, canonical scorer,
or T2.3.1 checkbox changed. The candidate is partial improvement
only; further sound FGA work, current law qualification, independent
review, and required hosted checks remain outstanding.


## Causal premise audit and hosted comparison (2026-12-02)

**FAIL. Retain Drain.** The authenticated T2.6.4 comparison confirms that
the current native Drain misses FGA on the full and held-out generated
corpora. Brain does not meet the switch rule. The independent evidence
reconciliation passed, not the grouping quality gate. The unchanged
T2.3.1 targets are GA ≥ 0.85 and FGA ≥ 0.60.

This is an evidence-only continuation to local #52
`4ee47f9f17cef5a497c37d6d24f86e6aade5bcdc`. The implementation and
earlier receipts remain unchanged.

### Source and evidence identity

The offline premise diagnostic in `/tmp/bind-pr52-premise.UEDMNM`
reads the original merged #40 source
`a58fd8cd30318edcd73df8a514fc3721a6f81c73`, the ten canonical corpus
checksum entries and seven retained local bare native prediction sets
in `/tmp/bind-pr52-lexical.FcGeqD`. It recomputes the local scores
with the unchanged #40 scorer. It also verifies the authenticated
#56 archive and raw receipt hashes and regenerates the separately
generated held-out corpus in memory.

The hosted candidate
`a905f55de60ebcb6f83233c554cef52cf20aa1c4` has identical Drain
implementation, tests, active and pending law bodies, native Drain
adapter, and native gate to the #52 source above. The #40 callsites,
generator, value generator, tokenization, reference Drain and metric
source are identical Git blobs. The premise diagnostic verifies the
full corpus regeneration byte-for-byte. Its seed is 1729; the full
corpus contains 4,000 records per profile and 28 templates. The
held-out corpus has 4,000 independently generated records and 22
templates, drawn from the fixed repo-disjoint list
`synthetic-swift-demo`, `synthetic-synthetic`. Training uses
`synthetic-node-demo`. Held-out is not a subset of full. All three
full formatter profiles normalize to the same 4,000 scoped message
inputs. Canonical bare input SHA-256:
`6a9c032e9fd5c0730ed3b0e908e5dfc227b6ead8a71c25b5f06b88dbaa1e8769`.
Canonical truth SHA-256:
`c8a3a06baba91ad46bdaab0c19a7407299a75dd67be6b33df5f1db401fbfee08`.

The offline diagnostic uses labels only for post-hoc error accounting,
collision counts, and explicitly named conditional oracles. It does
not fit or tune a miner, inject truth as a feature, relabel native
predictions, or change the scorer. Reference class-mask statistics use
the unchanged #40 Python reference tokenizer, not a new native lexer
run. Local projected prediction files do not contain complete raw
native token streams.

### Authenticated native comparison

[Hosted run 46890332190, attempt 1](https://github.com/snowdamiz/bind/actions/runs/46890332190)
dispatch SHA `2ef7406383d0b79c084d102df2bd4d690d570cfc`,
candidate SHA above, compiler pin
`749fab8e1137305258015af2b7b7a27632bf06e3).
The independent reconciliation in
`/tmp/bind-pr56-hosted-native.1rclkg/reconciliation.txt` reports
PASS for source, toolchain and binary identity, the 67 named Python
regressions with compiled specimens, training-only parameter selection, 72 native
replay records and arithmetic, shuffle summaries, and the actual
switch predicates. Both build commands, the regression command, and
the comparison command completed with exit 0. The comparison command
completed the diagnostic; neither miner qualified. The hosted receipt
contains aggregate scores, not raw line predictions, so the
reconciliation did not independently rescore hosted line assignments.
The local premise audit did rescore the retained local prediction
files.

The frozen training-only Brain parameters are weight 25 and branches
5. The masked comparison ran five paired shuffles (0 through 4) for
each split and each of the bare, pino and prefix profiles. The profile
scores agree. The run also retained the held-out mask-off control.

| Masked split | Drain GA median (min–max) | Drain FGA median (min–max) | Brain GA, FGA | Drain produced groups |
| --- | ---: | ---: | ---: | ---: |
| Full | .90850 (.88450–.90850) | .227488 (.209524–.227488) | 0, 0 | 182–183 |
| Held-out | .86875 (.59900–.86875) | .119601 (.112957–.119601) | 0, 0 | 279–280 |

The earlier sealed default measurement on pin 284e8485 remains GA
.88450 and FGA .209524 (182 groups, 22 exact). Shuffle 3109 remains
GA .90850 and FGA .227488 (183 groups, 24 exact). Neither the local
diagnostic nor the newer hosted median replaces the failed gate.

Brain's window-local grouping has a separate limitation on this
specific replay. At the configured 25 ms between arrivals, 4,000
records occupy two half-open 60-second windows of 2,400 and 1,600
records. Every one of the 28 full and 22 held-out templates crosses
both windows on every shuffle. Without cross-window stitching, no
whole-corpus group can be exact. This accounts for the observed zero
Brain GA and FGA; it is conditional on the tested window contract,
not a general impossibility result for Brain.

Brain's groups-per-ground-truth-template cost proxy is higher in
every masked pair: full excess 3.535714–4.607143 and held-out excess
2.909091–4.090909. These are template-cluster incidence ratios, not
actual admitted Jobs counts. Brain has negative median FGA gain in
every masked split and profile, and misses the standalone targets.
The unchanged §17 switch rule fails on quality and cost, regardless
of throughput. The synthetic 40-lines-per-second arrival clock is
not measured production unmatched-rate evidence. Captured
`no_callsite` input, the measured unmatched rate, and production
capacity and integration qualification are still missing.

### Four failure families in the retained #52 predictions

The diagnostic uses the unchanged scorer and the sealed default and
shuffle-3109 assignments. The following table separates pure excess
fragments from an impure group.

| Family (gold used only for diagnosis) | Rows | Default / shuffle-3109 result | Pure excess fragments |
| --- | ---: | --- | ---: |
| Unrestricted opaque rest value | 145 | 119 pure clusters in each order; 102 singletons, 17 groups of 2–4, none reaches 5 | 118 |
| Untyped leading word with two-word suffix (stopped and started) | 127 + 40 | 20 and 18 pure clusters in both orders; all width 3 | 19 + 17 |
| Boolean-like untyped terminal slot | 54 | Two pure clusters, three shared literal words | 1 |
| Paid and refunded operations | 53 + 43 | One impure group in default, separate exact groups in shuffle 3109 | 0 |

The opaque family has 123 distinct exact bodies of widths 1–5 and no
gold static tokens. It accounts for **118 of 155 pure excess
fragments**, despite being only 145 of 4,000 records. The
default has one merged pair, hence 28 + 155 − 1 = 182 output
groups and 462 incorrectly grouped records. Shuffle 3109 has
183 output groups and 366 incorrectly grouped records.

The cold paid/refunded join occurs on the first paid observation
at arrival position 90 (one-based). Its assigned cluster had only
the refunded observation at position 3. Both the untyped word
and the distinguishing literal differ. The protection for a
literal between two established values does not apply at this
cold join. This is a specific structural weakness, not authority
to declare every such differing word static. The held-out corpus
has 270 opaque records and 245 distinct opaque bodies of widths
1–5; the hosted aggregates do not establish how many held-out
opaque clusters were actually produced.

### Conditional bounds and observable evidence

FGA equals `2*Nc/(Ng+Np)`, where `Nc` is the number of exactly
correct groups, `Ng` the ground-truth group count and `Np` the
produced group count.

**Conditional label oracle, not a miner or a universal ceiling.**
Preserve all 119 pure opaque clusters as distinct groups and correct
all other 27 templates using labels. The unchanged scorer gives
27 exact groups, 146 output groups, GA .96375, and
FGA = 54/(28+27+119) = **.310345**. For this restricted case,
with the opaque template still inexact and every other template
exact, reaching .60 requires at most 35 opaque fragments. At
least 84 of the 119 must disappear. Fixing the other three
families while preserving the opaque fragments cannot pass.

The realized corpus does **not** prove an unconditional FGA
ceiling below .60. The diagnostic forms each equality key from
observed input, then checks collision counts against gold:

| Equality key | Full distinct / cross-template keys | Held-out distinct / cross-template keys |
| --- | ---: | ---: |
| Exact rendered bare body | 3,143 / 0 | 3,168 / 0 |
| Reference class-masked token sequence retaining literals | 1,824 / 0 | 2,315 / 0 |
| Only literal-versus-mask positions | 32 / 13 | 22 / 12 |

For the first two keys, the conditional label-assisted equality
oracle permits FGA 1.0 in both realized corpora. That says
the equality keys do not force a cross-template collision in
these samples. It does not supply the missing mapping between
distinct keys, prove causal learnability, or establish sound
production grouping. Repeated exact bodies include both static
and dynamic messages. The position-only key loses information:
the mixed keys touch 19 full and 15 held-out templates. The
conditional oracle that must keep these mixed keys together
achieves at most FGA .473684 and .466667, respectively.
That result applies only to that key restriction, not all
lexical methods.

The prior premise was that observable lexical roles, anchors and
length or position supply enough evidence for irrevocable online
assignment. The retained role and exact-cohort diagnostics found
zero causally eligible role sequences among 922 plain bare records.
Their hard negatives also merge independently emitting families
with identical role order or interleaved repeated static messages.

The new premise audit identifies observable signals those rules
do not capture:

- All 119 default opaque cluster births use words observed earlier
  somewhere in the stream. In 107 births all words previously
  occurred in a context with some reference class-masked token.
  None has an earlier identical body or reference-mask key. In
  shuffle 3109 those familiarity counts are 115 and 107.
- The stopped and started shapes have different stable two-word
  suffixes. For 19 and 17 successive births, respectively, a prior
  observation of the same gold template shares the suffix.
- The two terminal Boolean-like variants share three literal words.

The counts of same-template predecessors are post-hoc diagnostic
counts. The earlier body, token and suffix occurrences themselves
are visible at assignment time. Vocabulary familiarity in a
structured message does not establish a value's role in a new
context, and suffix or terminal variation alone does not
distinguish a variable position from separate static messages.
The premise audit includes identical scoped observed histories
with different valid source partitions, including opaque values,
shared-role families, static repetitions and class-like fixed
statuses. These are counterexamples to universal causal
correctness. They do not establish a universal population or
finite-corpus FGA bound. No source-independent distinction
sufficient to solve the dominant opaque family has been demonstrated.

### Identity, law and integration holds

The #54 durable candidate
`7b33a40cac0dc936a42fb59d823cd8b0a01ed9b4` persists an
immutable observation receipt for `(project_id, rec_seq)` with
the scoped service and stable cluster signature. New signatures
use `drain-v1:<first rec_seq>`. See
`lib/registry/cluster/registry_cluster.mpl:251–273` and
`db/migrations/postgres/20261126223552_shape_cluster_jobs.up.sql:23–45`
at that commit. The transaction writes the receipt before
checking admission. Replays return its signature. The job
request key binds the stable project, service and signature,
not the mutable pattern or samples. The marker and
`Jobs.enqueue_in` share the project-serialized transaction.
The existing sample cap is 20, each at most 512 UTF-8 bytes;
admission remains five records or at least two and 60 seconds,
subject to rolling project caps of 60 per hour and 500 per day.

The gap between a first observation and job admission is not a
right to change already assigned cluster identities. Singleton
daily review, provisional retention, and unadmitted markers
do not authorize merging receipts, cancelling an admitted job,
or changing worker identity. The label oracles above are not
valid durable reassignments. #54 remains unqualified; no
cluster contract, Jobs admission, schema, authorization or policy
changes are made here.

The earlier active `whitespace_width/3` V0003 (unsupported
explicit return) and unresolved pending `patterns.law` and
`timestamps.law` E0069 bindings remain blockers. The retained
284e8485 receipts are the actual last local verdicts for these
targets. The hosted 749fab8e build and grouping diagnostic is
not a fresh complete #52 law qualification. Mesh749's binding
authority does not prove these requirements, and its scalar
solver still refuses explicit return. Preserve the active and
pending laws. No V0002 or binding failure is reclassified as
V0003. Existing #56 law qualification, captured no-callsite
evidence, measured unmatched rate, downstream durable
admission, independent review and production/hosted acceptance
remain outstanding.

**Disposition:** keep the original scorer, corpus, GA and FGA
floors, task status and current conservative Drain. Brain is
not switched. Do not start another speculative lexical, role,
cohort or wildcard implementation on these receipts. Further
algorithm work requires a new, sound source of authorized
observable evidence and review of its contract. No acceptance
or policy decision is made here.

### Retained raw evidence

Local premise receipt: `/tmp/bind-pr52-premise.UEDMNM`.
Its diagnostic binds the implementation checkout at
`4ee47f9f17cef5a497c37d6d24f86e6aade5bcdc`, not this
documentation-only continuation. If rerunning, use that exact
source and the retained artifacts. The diagnostic itself is a
small offline Python script and does not run either miner.

| File | SHA-256 |
| --- | --- |
| `diagnostic.py` | `d012e0a261f3d1f8fa30984ee5655ca231b8fa8cc35e719a6227d22ba878db0f` |
| `report.json` | `1112e5cca6213adaf43acb27deac2904957c4fb0d6b485705d92e0d69eb98088` |
| `README.md` | `08799c8ac820f72550f4c26225bdc97daa6959ef693da9239a5b268423b5df2c` |

Authenticated #56 receipt:
`/tmp/bind-pr56-hosted-native.1rclkg`, artifact ID 15611355966.

| File | SHA-256 |
| --- | --- |
| `receipts.zip` | `b75e805414847c3a12583036714f13516eee30693408c458c5c07dc167e92d6a` |
| `raw/scores.json` | `df160ce5e03a017710ddcb071335d20b6dfbef8dc6650bd7f059c14caaafce00` |
| `verify-reconciliation.py` | `6b689a650da31aee077c885e423d2dd9655540eb091aa4745ec0bfe47bd98543` |
| `reconciliation.txt` | `b5ddd9869811f147cf6f1cbc7ce7ff9360e870603b8cff2405769957534e276f` |

The local `SHA256SUMS` and hosted `raw-files.sha256` manifests were
checked against the retained files before writing this continuation.
No new native run, compiler build, download, worktree, inference
experiment, publication or merge was performed for this receipt.

## 2026-12-02 — exact return-pin law diagnostic and binding continuation

The composed actual-main source is
`68b6a8378893c4b3890434ada7dee64da2f0c155` (Bind main
`8194b459e1d006babcfe783425bb66a00edb1fca`, recorded Mesh
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469`). The separate
hypothetical diagnostic `01c4fbb1f0886e130938a176aed68b2c1cb29f9f`
changes only that gitlink to reviewed but unlanded Mesh
`6a530dbb9161ad08a8b14068e32e781cfa8b8989`. Neither historical
source is replaced by this continuation.

[Manual mesh-laws run 46918862628](https://github.com/snowdamiz/bind/actions/runs/46918862628)
built that exact diagnostic compiler successfully (job 143594390843).
The [laws job 143605783111](https://github.com/snowdamiz/bind/actions/runs/46918862628/job/143605783111)
passed the active-law step, then failed the strict executable pending
inventory step. The trusted-base job was skipped (manual dispatch);
this is not a fresh PR-base preservation qualification. Later
grouping regressions, retry mutation controls and nightly proof artifact
upload were skipped. No overall law or production pass is claimed.

Authenticated GitHub API job log matched the retained raw log
byte-for-byte. Its SHA-256 is
`13a7eb2cf62f0b15cc0da62999ab843d341a5bf73dd48c387eba9850581dc480`.
Artifact 15629205832 is the 16,419-byte ZIP
`mesh-pending-law-receipts`, with GitHub-recorded and locally matched
SHA-256 `f9723dd279541494545ec44e592a443722d90eee3a5469baeefdcba813a9f1ba`.
The extracted JSONL SHA-256 is
`79a8d4093525e06a08b51596ad579eaa16302f613dda84824b7947ac042b596b`.
All 49 JSONL records occur in the authentic job log; the candidate/pin
and all 35 executable pending source hashes match the exact diagnostic
tree. There are 12 documented, non-executable pending entries, 33
executable files with 65 inventoried targets reporting actual
target-specific V0003, and two failed inventories. The summary is FAIL.
In Miner, `sample_prefix/1` (String/result scalar model limitation) and
`same_token_fields/6` (missing checked source owner for kernel model
String) are the two qualified-unsupported targets, not proofs.

The log contains 72 distinct active inventory entries across 14
packages and matching verified native-second-checker entries and
independent, project-matched verified replays for all 72. The four
Miner active entries include `whitespace_width/3` with unchanged digest
`0f3e0fbe8ac98f2ea226e9086777bbaeab03335cafc8bd95bf25e171d897f735`;
its replay obligation digest is
`c126e309455975b1afd6573e726e9f691b02c55a65517c6cabf1421d037f2990`.
Its earlier explicit-return V0003 is resolved on this exact diagnostic
pin, not by demotion or changing the law. The other active Miner
requirements are unchanged. The separate actual-main ebd pin does not
include the unlanded return fix.

### Binding scope and remaining limitations

| Actual failed inventory | Diagnostic | Source-only correction |
| --- | --- | --- |
| `lib/miner/laws-pending/patterns.law:10:1` | V0101: Private helper imports require a single law without premises | Split six original laws into individual files. Select exact public nominal context and isolate the four same-owner private helpers in `fit.law`. |
| `lib/miner/laws-pending/timestamps.law:9:36` | E0069: Invalid law body for `MinerTokens.bracketed_apache_end`: unknown type Input | Explicit `context from Redact.Lexer import Input`; keep the original private target and exact body. |

Both pins have the same result-law binding implementation in
`compiler/meshc/src/verify.rs` and `verify_private_helpers.rs`.
`bind_file` (verify.rs:1243, 1320, 1378) isolates unassigned private
helpers and rejects unused ordinary target imports. `check_law_context`
(2009–2338) requires public unambiguous checked declarations, exact
target/owner layout, closed field types and an authorized direct path
edge for dependency types. The actual `Input` struct
(`lib/redact/redact/lexer.mpl:1`) contains Bytes, List<Int> and Int;
`MinerTokens` imports it, and `lib/miner/mesh.toml` declares
`bind-redact = { path = "../redact" }`. The actual public
`MinerMatch.Fit` contains `Change`; the public `MinerTokens.Token`
contains `TokenKind`; the public `TokenSpan` contains `Token`.
The selected contexts are these original declarations, not substitute
types or private layout exposure. Inventory still has to establish
the exact target registry closure and typechecking; source inspection
alone cannot establish successful binding or supported proof.

`fit` uses the four actual same-module private helpers `slots`,
`fits_existing_span`, `fits_span` and `fits_anchored_slot`, with
no premises. The private-helper binding path
(verify_private_helpers.rs:86–189) still rejects public helpers and
foreign owners. `tokenize_with_masking` calls public
`MinerTokens.tokenize_spanned`; `apply_fit` calls public
`MinerMatch.same_token`; `routes_for` calls public
`Miner.first_route` and cross-owner public `MinerTokens.render`.
The ordinary imports and exact expected bodies remain unchanged in
intent; these are not authorized helper imports in the current result
law binder. Narrow upstream support for expressly selected checked
public helper identity (including the exact cross-owner route),
signature/layout closure and source/semantic provenance is required
before those bodies can inventory. Preserve reference and actual
call semantics, transitive effect/definedness checks, digest and
independent replay; reject wrong owner, visibility, alias, overload,
layout and unselected calls. Do not change implementation visibility,
expose private module layouts, invent premises, substitute helper
results or weaken requirements to get a checker verdict.

The seven original law declarations and expected-body bytes are
preserved, with no active-law edits or moves. `sample.law` and
`token-identity.law` are unchanged. None of the corrected files
has a new compiler receipt; do not classify them as supported,
unsupported, passing or falsified based on this source-only review.
The active/trusted checks, strict pending inventory, actual compiled
tests and proof/replay must be rerun with the exact new candidate pin.
Keep the actual ebd source separate from the hypothetical return
gitlink diagnostic.

### Reproducibility and disposition

The local receipt directory is
`/tmp/bind-dec2-failure-triage/pr52-return-auth-46918862628`.
It contains GitHub run/job/artifact metadata, the downloaded ZIP,
byte-matched job log, extracted JSONL and `authenticate.py` (run
from the Bind checkout using `python3 -B`). The script checks exact
source hashes, target identities, inventory/verification/replay
digests, statuses and qualified V0003 diagnostics against both
receipt streams. SHA-256 of the script:
`e3050c5ba1031ad2c88b715a9bc5d4d847d1ff3bbdcf0be12ec9c5fbb8ca9a98`.
SHA-256 of its complete `authenticated-report.json`:
`da4dc13f1cb237f3e68a66be660f8e1d60f8d5fce3c63664982adde815d1c3b6`.
This is receipt authentication and source-only review, not a new
Mesh build or execution.

**T2.3.1 FAIL remains independent of the law diagnostic.** No
algorithm, scorer, corpus, thresholds (GA ≥ 0.85, FGA ≥ 0.60),
compiled regressions, durable identity/Jobs contract, no-callsite
or unmatched-rate acceptance, Brain route or production hold changes.
The previously measured FGA failures remain; Brain is not switched.
No new PR, push, merge, build, install or container was performed.
