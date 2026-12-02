# Differential parser conformance harness (T2.1.6)

This directory contains the Python 3.10+ standard-library differential conformance harness for [§17](../../docs/plan/17-testing-evaluation.md) and [§5](../../docs/plan/05-parser-artifact.md). It compares the three live parser runtimes against one another and against pinned golden vector suites:

1. **Mesh runtime CLI** (`lib/parser`, built at `--opt-level 0` with pinned `meshc`).
2. **TypeScript runtime CLI** (`@bind/runtime-ts` `dist/cli.js` from a packed `bind-oss` tarball).
3. **ClickHouse SQL compiler** (`lib/parser_sql/tests/clickhouse`), evaluated with read-only batched `SELECT` queries against a loopback ClickHouse HTTP server (`localhost`, `127.0.0.1`, or `::1`).

## Layout

| File | Responsibility |
| --- | --- |
| `bind-oss/spec/differential/canonical.py` | Lossless JSON codec (`loads_lossless` / `dumps_lossless` via `Decimal`), exact int64 / IEEE 754 binary64 hex / timestamp / UTF-8 / JSON comparison, strict `FieldResult` validation, and SQL refusal classification. |
| `bind-oss/spec/differential/comparer.py` | Pairwise and expected-result comparison, SQL refusal disposition accounting, deterministic reproducer minimization, and self-contained reproducer serialization. |
| `bind-oss/spec/differential/constructed.py` | Expected field results for clean generated cases, computed from the bindings the generator chose. Fields with a literal collision or an open #45 numeric domain are counted as excluded from this oracle, never from pairwise comparison. |
| `bind-oss/spec/differential/generator.py` | Deterministic `SplitMix64` synthetic case generator with direct `O(1)` `(seed, case_index)` replay. Spends ~50% of its budget on `until`, `rest`, `quoted`, and `json` holes next to literals (§17). |
| `public-pin.json`, `public_checkout.py` | One explicit public Git commit/tree/blob pin shared by all Bind consumers; verifies the actual bytes and loads the public modules with no local copy or PYTHONPATH fallback. |
| `input_transport.py` | Private source spans for golden input envelopes, validated against decoded values with the shared comparator. Preserves raw structured inputs and replay evidence without changing the public codec. |
| `runners.py` | Subprocess/HTTP adapters (`MeshRunner`, `TsRunner`, `SqlRunner`) with Mesh 16 MiB chunking, loopback ClickHouse enforcement, and opt-in `SeededMismatchRunner` negative controls. |
| `cli.py` | CLI entry point with `golden`, `fuzz`, `replay`, and `self-check` subcommands. |
| `test_parser_diff.py` | Unit tests covering lossless numerics, IEEE binary64 bits, strict status validation, SQL refusal normalization, generator invariants, chunking, and seeded mismatch controls. |

## Source identity for golden inputs

Golden input is not the same as a canonical comparison value. The private
harness stores the exact UTF-8 JSON input fragment in `raw_input_json`,
including whitespace, number spelling, escapes and duplicate record members.
It rejects duplicate suite, vector and input envelope keys and validates the
complete fragment against the decoded input with the pinned shared JSON
comparator before emission. Mesh and TS receive the raw input field; SQL
receives the original object and args fragments through the existing string
encoders (text lines remain decoded strings). Batch limits include the actual
serialized UTF-8 input size. Generated cases use their unchanged deterministic
encoding.

New golden reproducers retain the validated fragment inside the case.
Pre-fix golden reproducers without source evidence must be re-created from
the pinned suites; their original lexical inputs cannot be reconstructed.
Generated replay and minimization retain the shared behavior; source-bound
golden cases are not minimized. The conventional SQL fixtures retain their
explicit raw body/args and spec overrides, including malformed-input controls.

## Lossless canonical comparison contract

- **Integers (`int`)**: exact signed 64-bit decimal strings (`[-2^63, 2^63 - 1]`), never routed through float64.
- **Floats (`float`)**: 16-character big-endian lowercase IEEE 754 binary64 hex (`+0.0` `0000000000000000` != `-0.0` `8000000000000000`; catches 1-ULP `scale` drift such as `1999 / 100` vs `1999 * 0.01`).
- **Timestamps (`timestamp`)**: compare exact signed 64-bit integer Unix milliseconds, including unsafe-for-JS-number integer lexemes from the TS CLI's `--format vector`. This comparison encoding does not settle the shared accepted timestamp domain.
- **Strings and enums (`string`, `enum`)**: exact UTF-8 byte equality with no Unicode normalization.
- **JSON (`json`)**: structural comparison preserving arbitrary-precision JSON numbers (`Decimal`) and distinguishing `bool` from `int`.
- **Field statuses**: strictly validated against `ok`, `redacted`, `dropped`, `missing`, and `parse_error`. The harness never guesses a parse status from SQL `NULL` or missing keys. Default mode compares `parse_error` status and records `code` differences as `diagnostic_code_diffs`; pass `--strict-error-codes` to fail on `parse_error.code` mismatches.
- **SQL refusals**: specs containing a text `json` hole (including inside `object.message`) must be refused by the SQL compiler with `unsupported_json_hole` (`documented_refusal`), while Mesh and TS are still compared on the same case. Unexpected SQL refusals or missing expected refusals always fail.

The pinned public contract includes object transport envelopes (extract paths
relative to `input.object` exactly once), integral numeric casts to Int64 and
explicit integer-unit `parse_time` rejecting out-of-Int64 inputs **before**
dividing to milliseconds. Once the transform runs, its integer-conversion
failure code is `invalid_time`; earlier hole validation, ordinary integer
casts and implicit timestamp conversion paths are unchanged. The
[open public domain decisions](https://github.com/snowdamiz/bind-oss/blob/72ecfb1734357b3b77696bfd4b8a8f43304a185d/spec/vectors/README.md#open-cross-runtime-domain-decisions-p2-follow-up)
are not new validation rules: safe-integer `scale` factors, exact Int64
timestamp results versus the reference's safe-integer range, and structured
JSON number precision still require agreement. The fuzzer does not round,
filter or whitelist these inputs to hide disagreements.

## Running the harness

Run all commands from the repository root. Set `BIND_OSS_CHECKOUT`
to the absolute root of an already available Bind-OSS Git checkout
at the exact commit in [public-pin.json](public-pin.json). Its public
core, suite and TypeScript tree identities must match the pin. No consumer
fetches or falls back to another copy at runtime.

```sh
export BIND_OSS_CHECKOUT=/absolute/path/to/bind-oss
python3 -B evals/parser-diff/public_checkout.py --suite-root "$BIND_OSS_CHECKOUT/spec/vectors/suites"
python3 -B evals/parser-diff/public_checkout.py --runtime-source
```

### 1. Unit tests

```sh
python3 -B -m unittest discover -s evals/parser-diff -p 'test_*.py' -v
python3 -B -m unittest discover -s lib/parser_sql/tests/clickhouse -p test_verify_options.py -v
```

### 2. Build pinned Mesh/SQL CLIs and install packed `@bind/runtime-ts`

Build the Mesh parser CLI and SQL compiler fixture at `--opt-level 0` (see [lib/parser/README.md](../../lib/parser/README.md) and [lib/parser_sql/README.md](../../lib/parser_sql/README.md)):

```sh
mkdir -p .build
"$MESHC" build lib/parser --opt-level 0 --output .build/bind-parser-vectors
"$MESHC" build lib/parser_sql/tests/clickhouse --opt-level 0 --output .build/bind-parser-sql-compile
```

Pack and install `@bind/runtime-ts` from that same verified checkout.
Use an isolated install prefix and pass its installed
`node_modules/@bind/runtime-ts/dist/cli.js` to `--ts-runner`.
Start or target a loopback ClickHouse server
(e.g. `clickhouse/clickhouse-server:26.3.72.6` on `http://127.0.0.1:<port>`).

The checkout pin in `public-pin.json` is the source of truth for the
normal PR/nightly and reusable D19 workflows as well as direct CLI,
replay and tests. The CLI rejects a different `--bind-oss-ref` or
`BIND_OSS_REF`; historical **seeds** replay with the current verified
core, not a caller-supplied historical provenance label. CI verifies
the actual tracked TS source before it packs. For local executable
paths the caller still must build the runners from the recorded
sources; the checkout verifier does not authenticate arbitrary binaries.

The current pin is the actual merged Bind-OSS #10 commit
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`, containing 933 public
golden vectors and the shared four-module differential core. Its
three tree identities and all four core blobs are recorded in the
pin file. Both hosted workflows refuse a pin with
`publication_ready: false`. The public source qualification is
separate from Bind's actual hosted parser and full-duration differential
qualification, which remain required; see
[the consumer handoff](../../docs/gates/parser-core-relocation.md).

### 3. Golden corpus conformance

```sh
python3 evals/parser-diff/cli.py golden \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --strict-error-codes \
  --suites "$BIND_OSS_CHECKOUT/spec/vectors/suites"
```

### 4. Seeded discrepancy negative controls (`self-check`)

Verifies the clean baseline and proves four opt-in benign mismatches (`ts:float_scale_ulp`, `mesh:int64_precision_loss`, `sql:status_drop_to_missing`, `sql:sql_unexpected_refusal`) are caught and replayed identically by fresh runner processes:

```sh
python3 evals/parser-diff/cli.py self-check \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --strict-error-codes \
  --suites "$BIND_OSS_CHECKOUT/spec/vectors/suites"
```

### 5. Bounded deterministic fuzzing and replay

Use `--cases N` for fixed case counts or `--cases 0 --max-seconds 600` (10-minute PR budget) / `--cases 0 --max-seconds 3600` (1-hour nightly budget):

```sh
python3 evals/parser-diff/cli.py fuzz \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --seed bind-t216-v1 \
  --cases 200 \
  --batch-size 50 \
  --minimize \
  --out-dir .build/parser-diff-fuzz
```

Replay any failing case directly from a saved reproducer JSON or from its deterministic `(seed, case_index)` pair:

```sh
python3 evals/parser-diff/cli.py replay \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --reproducer .build/parser-diff-fuzz/reproducers/fuzz_000026_tricky_delimiters.json

python3 evals/parser-diff/cli.py replay \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --seed bind-t216-v1 \
  --case-index 190
```

## Verification results

### December 2 — exact-pin local qualification after law-gate integration

See the [retarget qualification receipt](../../docs/gates/parser-differential.md)
for the current three-runtime golden and deterministic generated results, the
native test failure, and the actual pending-law inventory diagnostics. The
hosted workflow did not start because of an account billing/spending-limit
block. A clean corpus alone does not close T2.1.6.

### December 1 — 747-vector conformance candidate

The earlier exact 535-vector hosted run [46719766673](https://github.com/snowdamiz/bind/actions/runs/46719766673/job/142917841660) recorded **535/535 strict golden parity** (507 SQL evaluations and 28 documented refusals), **4/4 seeded cases caught and replayed**, and **24/500 historical generated disagreements**. The 610-second current run recorded 2,050 cases, 1,950 passing and 100 strict disagreements (30 diagnostic-code differences). These are actual baseline measurements; they are not a clean fuzz qualification.

This revision pins public corpus `ed0782a03ed46844b7904807c7d56a2e4a4caa05` and runtime `526f0affccc48b2c8a720d116229cfef6526afd3` (747 vectors in 8 suites; 719 SQL-supported, 28 documented refusals). Correct settled boolean-to-float, quoted-escape, scale/unit strict numeric string, trailing-decimal and leading-dot Unix seconds semantics across the applicable runtimes. Retain exact structured Int64 source tokens through the TypeScript/reference fixture boundary without changing public direct-number/BigInt semantics or recovering precision after a binary64 transform. The three pending parser laws remain under M17 #41. The new corpus regenerates byte-for-byte and the actual Python transport loads all 747 cases. Raw duplicate-member inputs also have direct Mesh and SQL fixtures.

### December 1 — 761-vector conformance candidate

Public corpus `ffc78700fe0ed132e442f4ad79bbe432828d228a`, TS runtime `12ccdcb5d12bf14eb16a7d1bf4ff0b8e4ae0bcf8`: 761 vectors (733 SQL-supported and 28 documented refusals). Four additional settled categories are covered: negative zero in a validated integer hole before its first float/scale/unit operation, preservation of the first enum-map input lexeme, canonical missing-key error mapping, and maximal contiguous IPv6 scanning. The 14 new and 747 existing vectors retain their respective contracts. Focused source runs replayed six minimized current hosted witnesses. The earlier 747-vector candidate's real compiled matcher test exposed a stale expectation that captured a trailing decimal point before an attached literal; the test now rejects that invalid decimal capture consistent with the corrected grammar. CI retains up to 100 minimized witnesses per historical or bounded fuzz lane, instead of 25. Neither a new three-runtime parity rate nor a fix for general JSON precision is claimed.

Full current hosted strict corpus, regression, self-check and fuzz qualification remain pending. General lossless JSON numbers (including known remaining as_json discrepancies), scale operand and timestamp result domains remain unresolved under #45. No disagreement is excluded or relabeled as a success.

### December 1 recovery — current inputs, hosted full parity pending

Recovered the seven harness files using
`git archive d5bf80ad evals/parser-diff | tar -x`.
The archived harness in [`d2b2a9a`](https://github.com/snowdamiz/bind/tree/d2b2a9a6b4b5954ba2cfc1ad6f24df8b1f4c123b/evals/parser-diff)
is byte-identical to the integrated copy in `d5bf80ad` before the recovery
changes. The comparer, generator, runner adapters and canonical codec are
unchanged, including all historical seed/index mappings and mismatch controls.

- **Public #5**: 535 vectors across seven suites (22 more than the 513-vector
  private parser receipt; 34 more than the historical 501-vector differential
  receipt), 507 SQL-supported and 28 documented SQL refusals. [Hosted schema
  and vectors check](https://github.com/snowdamiz/bind-oss/actions/runs/46716402365/job/142889543882).
- **Public #6**: build and typecheck succeeded, **63/63 tests passed**, and
  all 535 vectors passed in its [hosted runtime check](https://github.com/snowdamiz/bind-oss/actions/runs/46716439406/job/142889677586).
  The two public revisions have identical corpus content.
- **Private harness**: 20/20 focused Python unit tests passed (18 recovered
  tests plus exact provenance and current TS vector-envelope/precision adapter
  tests). The latter uses a stubbed CLI response, not a live runtime.
  A separate static load of the exact #5 archive verified all 535 expected
  result shapes and field names, manifest SHA-256 hashes/counts, structural
  SQL support/refusal declarations (507/28), and lossless input roundtrips.
  This is not an assertion that a private runtime has produced those results.
- **Private Mesh**: normalized integer conversion errors inside
  `timestamp(value, format, context)` for `unix_ms`, `unix_us`, `unix_ns`
  to `invalid_time`, including out-of-range inputs in the new
  `vec_tr_parse_time_unix_ns_int64_overflow` and
  `vec_tr_parse_time_unix_ns_int64_underflow` vectors. Added three compiled
  parser regression tests and a pending law (M17, [#41](https://github.com/snowdamiz/bind/issues/41)).
  Neither the numeric domain nor the implicit timestamp/int-cast path was
  changed. The compiler is absent from the recovery checkout; the new Mesh
  tests and law have not run here.

Historical focused check and read-only provenance commands used at the recorded recovery revision (not current checkout instructions):

```sh
git diff --stat d2b2a9a d5bf80ad -- evals/parser-diff
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s evals/parser-diff -p 'test_*.py' -v
gh api repos/snowdamiz/bind-oss/commits/6cbbba645ff5016dd17e0faa7598b697ccf20eea/check-runs
gh api repos/snowdamiz/bind-oss/commits/746a80cf12a8b861419c8a0626db287ab8a95075/check-runs
gh run view --repo snowdamiz/bind-oss --job 142889677586 --log
```

The static corpus check loaded `spec/vectors` from
`gh api repos/snowdamiz/bind-oss/tarball/6cbbba645ff5016dd17e0faa7598b697ccf20eea`
into a temporary directory and exercised `load_golden_suites`,
`validate_match_result`, `classify_spec_sql_support` and
`loads_lossless(dumps_lossless(case["input"]))`. The receipt:

```text
Static pinned corpus check: 535 vectors / 7 suites; 507 SQL supported / 28 documented refusals; all manifest hashes, field shapes, SQL declarations and input roundtrips agree.
```

For hosted qualification at the original 535-vector baseline, run `meshc test lib/parser`, build its pinned
runners, run `golden --strict-error-codes` and `self-check` over all 535
vectors with the arguments above, rerun the three historical deterministic
seeds (200/100/200 cases with `--minimize`), then run the 10-minute PR and
one-hour nightly comparisons. Preserve any new minimized cases.

### Historical verified heads (`corpus:32b99e0+pr6:f131008`)

Verified locally against:
- **Mesh CLI**: `lib/parser` at commit `6c4b6d9a2137b5e5a4f65c80ac953c26e4a9c99c`, built with `meshc 0.1.8` (`61f423a8a32eff8ab929df84c10411b17e5ff088`) at `--opt-level 0`.
- **SQL compiler**: `lib/parser_sql/tests/clickhouse` at commit `b952948fdbd6049cfe819c054792914f135b44b6`, built with `meshc 0.1.8` (`61f423a8a32eff8ab929df84c10411b17e5ff088`) at `--opt-level 0`, evaluated against loopback `clickhouse/clickhouse-server:26.3.72.6`.
- **TypeScript CLI**: freshly packed and installed `@bind/runtime-ts@0.1.0` tarball (`shasum e152723678000800b26ec64cc3b542f66893b5dd`) from `snowdamiz/bind-oss` PR #6 (`f13100824d39a49b0fa5113efccc1319e5cbd916`) on Node `v26.13.1`.
- **Public golden corpus**: `snowdamiz/bind-oss` PR #5 (`32b99e0e65983a9c36397582ebf0a3754160a845`, 501 vectors across 7 suites).

#### Clean pinned corpus (`32b99e0`) and harness controls

- **Unit tests**: 18/18 passed.
- **Public golden corpus (`32b99e0`)**: **501/501 passed, 0 disagreements, 0 `diagnostic_code_diffs`** under `--strict-error-codes` (`sql={'evaluated': 474, 'documented_refusal': 27}`).
- **Seeded discrepancy `self-check` on `32b99e0`**: baseline 501/501 clean; all 4 seeded discrepancies (`ts:float_scale_ulp`, `mesh:int64_precision_loss`, `sql:status_drop_to_missing`, `sql:sql_unexpected_refusal`) were caught and identically replayed.

#### Mismatches observed outside the clean corpus (`f131008` vs `6c4b6d9` / `b952948`)

Rerunning all three prior deterministic seeds with `--minimize` (500 synthetic cases total) reproduced **the exact same 24 disagreements** as `8174b1d` (0 resolved, 0 newly introduced), with **0 semantic disagreements between Mesh `6c4b6d9` and ClickHouse SQL `b952948`** (439 SQL-evaluated cases + 61 documented `unsupported_json_hole` refusals). Direct `cli.py replay` of saved reproducers from the prior receipt against the new heads also reproduced every category identically.

| Seed | Cases | Passed | Disagreements | SQL evaluated / refused | `diagnostic_code_diffs` | Minimized reproduction case IDs |
| --- | ---: | ---: | ---: | --- | ---: | --- |
| `bind-t216-v1` | 200 | 192 | 8 | 177 / 23 | 38 | `fuzz_000003_numeric_ieee_int64`, `fuzz_000026_tricky_delimiters`, `fuzz_000047_numeric_ieee_int64`, `fuzz_000114_numeric_ieee_int64`, `fuzz_000125_object_and_args`, `fuzz_000177_numeric_ieee_int64`, `fuzz_000183_numeric_ieee_int64`, `fuzz_000190_numeric_ieee_int64` |
| `bind-t216-v2` | 100 | 96 | 4 | 91 / 9 | 0 | `fuzz_000007_numeric_ieee_int64`, `fuzz_000047_object_and_args`, `fuzz_000063_object_and_args`, `fuzz_000074_numeric_ieee_int64` |
| `bind-t216-v3` | 200 | 188 | 12 | 171 / 29 | 18 | `fuzz_000027_object_and_args`, `fuzz_000032_object_and_args`, `fuzz_000088_scalar_boundaries`, `fuzz_000091_numeric_ieee_int64`, `fuzz_000093_numeric_ieee_int64`, `fuzz_000103_numeric_ieee_int64`, `fuzz_000117_numeric_ieee_int64`, `fuzz_000144_numeric_ieee_int64`, `fuzz_000151_object_and_args`, `fuzz_000157_numeric_ieee_int64`, `fuzz_000163_numeric_ieee_int64`, `fuzz_000174_numeric_ieee_int64` |

Disagreement breakdown across the 24 minimized reproducers (all packed TS `f131008` vs Mesh `6c4b6d9` & SQL `b952948`):

| Category | Count | Example deterministic reproducer | Mesh & SQL | Packed TS (`f131008`) |
| --- | ---: | --- | --- | --- |
| Structured JSON numbers outside `±(2^53 - 1)` in `input.args` / `input.object` | 16 | `bind-t216-v1` indices `3`, `47`, `114`, `125`, `177`, `183`; `bind-t216-v2` indices `47`, `63`, `74`; `bind-t216-v3` indices `27`, `91`, `93`, `103`, `144`, `157`, `174` | Exact int64 or lossless JSON number | Float64 rounding via JS `JSON.parse()` (`9007199254740992`, `int_overflow`, or `±9223372036854776000`) |
| `cast` from structured `bool` to `float` | 4 | `bind-t216-v1` index `190`; `bind-t216-v2` index `7`; `bind-t216-v3` indices `117`, `163` (`args: [false]`) | `parse_error(cast_failed)` | `ok(float, 0000000000000000)` |
| `scale` on structured numeric string | 2 | `bind-t216-v3` indices `32`, `151` (`args: [..., "1999", ...]`, `scale div 100`) | `ok(float, 4033fd70a3d70a3d)` | `parse_error(type_mismatch)` |
| Invalid backslash escape in `quoted` hole | 1 | `bind-t216-v1` index `26` (`"pre\post"`) | `matched: false` | `matched: true` |
| Trailing decimal-point `float` lexeme | 1 | `bind-t216-v3` index `88` (`19.99019.`) | `matched: true` (`19.0`) | `matched: false` |

In addition, out-of-corpus fuzz cases recorded diagnostic `parse_error.code` differences where all runtimes agreed on `status="parse_error"` (e.g., `int_overflow` vs `invalid_time` on overflowing timestamps, and `type_mismatch` vs `missing_hash_key` when HMAC keys are absent).

### Prior preserved receipt (`corpus:8695ca3+pr6:8174b1d`)

Verified against `bffd6ff` (`lib/parser` & `lib/parser_sql` at `--opt-level 0` on `meshc 0.1.8` `61f423a8`), packed `@bind/runtime-ts@0.1.0` (`shasum 13363bc2e64a709aaa0c7fcbd60c6af751cdf994`) from `snowdamiz/bind-oss` PR #6 (`8174b1d5b1f7cc017834b0f79db5ad2cba37776a`), loopback ClickHouse `26.3.72.6`, and `snowdamiz/bind-oss` PR #5 (`8695ca3b1d60142e1350d7a5c6264b01f15a3237`, 482 vectors):
- **Public golden corpus (`8695ca3`)**: 482/482 passed, 0 disagreements, 0 `diagnostic_code_diffs` (`sql={'evaluated': 455, 'documented_refusal': 27}`), including `--strict-error-codes`; `self-check` 4/4 seeded controls caught & replayed.
- **Deterministic fuzzing (`bind-t216-v1` [200], `bind-t216-v2` [100], `bind-t216-v3` [200])**: 0 Mesh-vs-SQL disagreements across 439 SQL-evaluated cases (+61 documented refusals); 24 TS (`8174b1d`) disagreements (8 / 4 / 12) matching the exact 24 case IDs and 5 categories listed above.

## Open gates

- **Nightly clean qualification is still open**: the 1-hour nightly differential fuzzing check (§17, `--cases 0 --max-seconds 3600`) has not qualified clean across all three runtimes. The December 2 exact-pin local historical rerun still has 12 disagreements among 500 cases, even with zero strict golden disagreements. See the retarget qualification receipt above.
- **CI qualification**: `.github/workflows/parser-differential.yml` wires the exact public pins into the PR (10-minute) and nightly (1-hour) workflows. Successful hosted receipts and the hourly Mesh bump integration are still required.
- **Mesh compiler qualification**: Mesh binaries remain pinned to `--opt-level 0` per [lib/parser/README.md](../../lib/parser/README.md) until `--opt-level 2` and `MESH_GC_STRESS=1` pass compiler qualification.
