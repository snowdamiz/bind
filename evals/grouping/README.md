# `evals/grouping` — Benchmark Generator and Grouping Scorer (T2.6.3)

Deterministic benchmark generator and Loghub-2.0 grouping/parsing scorer specified in `docs/plan/17-testing-evaluation.md` (task **T2.6.3** in `docs/plan/21-task-breakdown.md`).

- **Zero external runtime dependencies**: Node.js `>= 20` ESM only.
- **Independent from the code indexer**: reads `CallSite` JSON directly (`fixtures/callsites/` ships P2 hand-written skeletons for `shop-node`, `shop-swift`, and a synthetic corpus covering all 11 hole classes).

## Limitation: Independent Drain Integration Unavailable

The production Drain miner (**T2.3.1**, `services/loader` in Mesh) does not exist in this repository yet, so live Drain numbers cannot be measured here.

To wire Drain (or Brain, **T2.6.4**) once built, invoke `eval` with `--miner-cmd`:

```sh
node evals/grouping/src/cli.mjs eval \
  --condition mined \
  --profile bare \
  --lines 10000 \
  --shuffles 5 \
  --miner-cmd "<path-to-mesh-drain-cli>" \
  --miner-only-targets \
  --check-targets
```

Running `eval` without `--miner-cmd` or `--predictions` exits with status `2` and prints this disclosure rather than substituting a non-production miner.

## Root `Makefile` Hook (For Parent Integration)

This package intentionally leaves the root `Makefile` untouched. Parent integration can expose `make eval-grouping` via:

```makefile
eval-grouping:
	$(MAKE) -C evals/grouping eval-grouping
```

## External Miner Protocol (`--miner-cmd`)

Any independent miner executable (Drain, Brain, or full matcher pipeline) integrates via NDJSON over `stdin`/`stdout`:

- **`stdin`**: `records.ndjson` — one `RawRecord` JSON object per line (`line_id` is the 0-based line index).
- **Environment**: `BIND_CONDITION`, `BIND_PROFILE`, `BIND_TOTAL_LINES`.
- **`stdout`**: `predictions.ndjson` — one JSON object per line:
  ```json
  {"line_id": 0, "cluster_id": "c_1", "template": "order <*> paid <*> in <*>ms"}
  ```

## Generator (`src/generator.mjs`)

Implements all six steps in section 17:

1. **Reads `CallSite` JSON** pinned at a 40-hex-char `commit_sha` (manifest object, JSON array, or NDJSON). Skips `completeness: "opaque"` call sites per section 4 and collapses identical skeletons into one ground-truth `template_id` while preserving individual `site_id`s.
2. **Evidence-driven hole generators** (`src/hole-generators.mjs`) cover all 11 section 5 hole classes (`word`, `int`, `float`, `uuid`, `hex`, `ip`, `time`, `quoted`, `json`, `until`, `rest`), multi-token free text with varying token counts, and `2%` next-literal injection on eligible holes (`--next-literal-rate`).
3. **Four conditions**: `sdk` (`tpl` + `callsite`), `otel` (`body` + `code.file.path` + `code.line.number`), `text` (`body` only, index available), `mined` (`body` only, index withheld).
4. **Three formatter profiles** for `text` and `mined`: `bare`, `pino_json`, `timestamp_level`.
5. **Zipf-distributed volume** (`--zipf-s`, default `1.0`) allocated deterministically via Hamilton largest-remainder, plus independent `--shuffle-seed` so multi-shuffle runs replay the exact same multiset of lines in different arrival orders.
6. **Artifacts written**: `records.ndjson`, `manifest.ndjson`, `meta.json`, and `templates.json`.

## Scorer (`src/scorer.mjs`)

Computes exact Loghub-2.0 metrics (section 17):

- **GA**: share of lines whose predicted group equals the ground-truth group of the line's template.
- **PA**: share of lines whose predicted template equals the ground-truth template token-for-token.
- **FGA**: harmonic mean of `PGA = Nc / Np` and `RGA = Nc / Ng`.
- **FTA**: harmonic mean of `PTA = Nc_hat / Np` and `RTA = Nc_hat / Ng`.
- **Miner cost metrics**: `jobs_per_template` (splits), `templates_per_cluster` (merges), `split_templates`, `merged_clusters`.
- **Multi-shuffle aggregation**: median, min, max, and range across $k$ arrival-order shuffles (section 17 uses 5 shuffles).

## Commands

```sh
# Run all unit, exact-fixture, and CLI tests
make -C evals/grouping test

# Score the small exact-score fixture (perfect and mixed split/merge/token-error cases)
make -C evals/grouping score-fixture

# Verify section 17 sdk/otel 1.0 grouping invariant
make -C evals/grouping eval-oracle

# Generate a deterministic corpus on disk
node evals/grouping/src/cli.mjs generate \
  --out /tmp/bind-bench \
  --condition mined \
  --profile pino_json \
  --lines 1000 \
  --seed bind-eval-v1
```
