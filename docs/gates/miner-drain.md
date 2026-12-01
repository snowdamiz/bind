# T2.3.1 — native Drain recovery

**Status: recovered source and projection tests; not a green grouping gate.**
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
- D20: active whitespace-width law, with String/Bytes and custom
  token/fit/collection contracts in [laws-pending](../../lib/miner/laws-pending/README.md)
  under [M17 #41](https://github.com/snowdamiz/bind/issues/41). No active law
  was moved out of verification. Actual checker support and proof replay are
  still unqualified on the recorded pin.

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
counts, or an impossible final alignment/literal conflict fail replay.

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

Focused projection/protocol checks on the recovery checkout:

```sh
python3 -B -m unittest evals.grouping.test_native_drain -v
```

**10 passed, 4 skipped** (the latter require `BIND_DRAIN_BINARY`).
The ten tests exercise byte projection, Pino duplicates/escapes, prefix
metadata, object-only scopes, final span expansion, ID isolation and
validation. These tests supply explicit trace fixtures, not a Python miner
or a substitute grouping run. The four native integration tests cover
real final generalization, eviction, non-reuse, typed and variable-width
masking, oversized singletons, and formatter/object paths. They must run
against the built binary on the hosted toolchain.

`command -v meshc` found no executable;
`git submodule status vendor/mesh` reports
`-61f423a8a32eff8ab929df84c10411b17e5ff088 vendor/mesh`.
No compile, compiled regression, law verification or current benchmark
run was performed on this checkout.

Historical reference only: [`6459afa:docs/gates/miner.md`](https://github.com/snowdamiz/bind/blob/6459afa/docs/gates/miner.md)
reports median GA 0.9770 / FGA 0.9032 for an earlier 1,000-line,
15-template generator with five shuffles, and a 10,000-line Pino FGA
0.5909. That was a different generator/scorer/replay interface from #40
and is not evidence for the current targets. #40's own
[Python reference report](../../evals/grouping/REPORT.md) is also not a
native Drain result.

## Hosted qualification command

On a hosted runner with the separately recovered `lib/redact` and the
compiler/runtime built from the recorded Mesh pin, set `MESHC` to the
absolute compiler path (or put the pinned compiler on PATH). From the
repo root, execute in the disposable hosted fork, not the live checkout:

```sh
t3 fork-exec -- bash -lc '
  set -euo pipefail
  meshc_bin="${MESHC:-$(command -v meshc)}"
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

Remaining work: pin-qualified Mesh compile/test/laws, actual native
projection integration tests, and a current-corpus native metric run.
Record the observed scores and compiler evidence before marking T2.3.1
done. T2.3.2 (durable samples/jobs), T2.6.4 (Brain and its comparison), and
the production loader are separate tasks.
