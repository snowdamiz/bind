# Differential parser conformance harness (T2.1.6)

This directory contains the Python 3.10+ standard-library differential conformance harness for [§17](../../docs/plan/17-testing-evaluation.md) and [§5](../../docs/plan/05-parser-specs.md). It compares the three live parser runtimes against one another and against pinned golden vector suites:

1. **Mesh runtime CLI** (`lib/parser`, built at `--opt-level 0` with pinned `meshc`).
2. **TypeScript runtime CLI** (`@bind/runtime-ts` `dist/cli.js` from a packed `bind-oss` tarball).
3. **ClickHouse SQL compiler** (`lib/parser_sql/tests/clickhouse`), evaluated with read-only batched `SELECT` queries against a loopback ClickHouse HTTP server (`localhost`, `127.0.0.1`, or `::1`).

## Layout

| File | Responsibility |
| --- | --- |
| `canonical.py` | Lossless JSON codec (`loads_lossless` / `dumps_lossless` via `Decimal`), exact int64 / IEEE 754 binary64 hex / timestamp / UTF-8 / JSON comparison, strict `FieldResult` validation, and SQL refusal classification. |
| `comparer.py` | Pairwise and expected-result comparison, SQL refusal disposition accounting, deterministic reproducer minimization, and self-contained reproducer serialization. |
| `generator.py` | Deterministic `SplitMix64` synthetic case generator with direct `O(1)` `(seed, case_index)` replay. Spends ~50% of its budget on `until`, `rest`, `quoted`, and `json` holes next to literals (§17). |
| `runners.py` | Subprocess/HTTP adapters (`MeshRunner`, `TsRunner`, `SqlRunner`) with Mesh 16 MiB chunking, loopback ClickHouse enforcement, and opt-in `SeededMismatchRunner` negative controls. |
| `cli.py` | CLI entry point with `golden`, `fuzz`, `replay`, and `self-check` subcommands. |
| `test_parser_diff.py` | Unit tests covering lossless numerics, IEEE binary64 bits, strict status validation, SQL refusal normalization, generator invariants, chunking, and seeded mismatch controls. |

## Lossless canonical comparison contract

- **Integers (`int`)**: exact signed 64-bit decimal strings (`[-2^63, 2^63 - 1]`), never routed through float64.
- **Floats (`float`)**: 16-character big-endian lowercase IEEE 754 binary64 hex (`+0.0` `0000000000000000` != `-0.0` `8000000000000000`; catches 1-ULP `scale` drift such as `1999 / 100` vs `1999 * 0.01`).
- **Timestamps (`timestamp`)**: exact signed 64-bit integer Unix milliseconds.
- **Strings and enums (`string`, `enum`)**: exact UTF-8 byte equality with no Unicode normalization.
- **JSON (`json`)**: structural comparison preserving arbitrary-precision JSON numbers (`Decimal`) and distinguishing `bool` from `int`.
- **Field statuses**: strictly validated against `ok`, `redacted`, `dropped`, `missing`, and `parse_error`. The harness never guesses a parse status from SQL `NULL` or missing keys. Default mode compares `parse_error` status and records `code` differences as `diagnostic_code_diffs`; pass `--strict-error-codes` to fail on `parse_error.code` mismatches.
- **SQL refusals**: specs containing a text `json` hole (including inside `object.message`) must be refused by the SQL compiler with `unsupported_json_hole` (`documented_refusal`), while Mesh and TS are still compared on the same case. Unexpected SQL refusals or missing expected refusals always fail.

## Running the harness

Run all commands from the repository root.

### 1. Unit tests

```sh
python3 -m unittest discover -s evals/parser-diff -p 'test_*.py' -v
```

### 2. Build pinned Mesh/SQL CLIs and install packed `@bind/runtime-ts`

Build the Mesh parser CLI and SQL compiler fixture at `--opt-level 0` (see [lib/parser/README.md](../../lib/parser/README.md) and [lib/parser_sql/README.md](../../lib/parser_sql/README.md)):

```sh
mkdir -p .build
"$MESHC" build lib/parser --opt-level 0 --output .build/bind-parser-vectors
"$MESHC" build lib/parser_sql/tests/clickhouse --opt-level 0 --output .build/bind-parser-sql-compile
```

Pack and install `@bind/runtime-ts` from `bind-oss` (current verified PR #6 `f131008`) into an isolated prefix, then pass the installed `node_modules/@bind/runtime-ts/dist/cli.js` to `--ts-runner`. Start or target a loopback ClickHouse server (e.g. `clickhouse/clickhouse-server:26.3.72.6` on `http://127.0.0.1:<port>`).

### 3. Golden corpus conformance

```sh
python3 evals/parser-diff/cli.py golden \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --strict-error-codes \
  --suites "$BIND_OSS_CORPUS/spec/vectors/suites"
```

### 4. Seeded discrepancy negative controls (`self-check`)

Verifies the clean baseline and proves four opt-in benign mismatches (`ts:float_scale_ulp`, `mesh:int64_precision_loss`, `sql:status_drop_to_missing`, `sql:sql_unexpected_refusal`) are caught and replayed identically by fresh runner processes:

```sh
python3 evals/parser-diff/cli.py self-check \
  --mesh-runner .build/bind-parser-vectors \
  --sql-compiler .build/bind-parser-sql-compile \
  --ts-runner "$TS_CLI" \
  --clickhouse-url "$TEST_CLICKHOUSE_URL" \
  --suites "$BIND_OSS_CORPUS/spec/vectors/suites"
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

### Current verified heads (`corpus:32b99e0+pr6:f131008`)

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

- **Nightly clean qualification is still open**: the 1-hour nightly differential fuzzing check (§17, `--cases 0 --max-seconds 3600`) has not qualified clean across all three runtimes because all 24 out-of-corpus TS disagreements listed above still reproduce on `f131008` and must be resolved (and minimized into new golden vectors) before closing nightly qualification.
- **CI workflow integration**: no workflow files are modified in this change; PR (10-minute) and nightly (1-hour) workflow wiring will run this harness once runtime fixes and pinned checkout automation land.
- **Mesh compiler qualification**: Mesh binaries remain pinned to `--opt-level 0` per [lib/parser/README.md](../../lib/parser/README.md) until `--opt-level 2` and `MESH_GC_STRESS=1` pass compiler qualification.
