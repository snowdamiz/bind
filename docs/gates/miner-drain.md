# T2.3.1 — native Drain recovery

**Status: R1 source and projection tests; not a green grouping gate.**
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
