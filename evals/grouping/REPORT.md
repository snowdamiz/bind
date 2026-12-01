# T2.6.3 grouping baseline

## Measured run

Command (from repo root):

```sh
python3 -B -m evals.grouping run
```

Python 3.13.16, seed 1729, 4,000 logical lines per condition/profile, 30 synthetic CallSites (30/30 emit), 28 ground-truth templates. Volumes range from 1,012 to 37 lines across the templates. All 11 hole classes occur. Of 5,029 generated distinct hole values, 731 permit literal injection and 101 contained an injected next literal (101 observed collisions; 2.01%). The same default fixture is used; reserving one line for each emitting CallSite slightly changes the Zipf allocation and generated values.

Reference Drain: depth 4, max children 100, similarity 0.4, class masking enabled, default seeded arrival order. Each profile starts with an empty miner. Metrics are rounded to four decimals:

| Condition | GA | PA | FGA | FTA | Predicted groups | Exact groups | Exact groups + tokens |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| mined/bare | 0.3845 | 0.6785 | 0.0527 | 0.0492 | 541 | 15 | 14 |
| mined/pino | 0.3240 | 0.0000 | 0.1004 | 0.0000 | 211 | 12 | 0 |
| mined/prefix | 0.3845 | 0.0000 | 0.0971 | 0.0000 | 281 | 15 | 0 |

The section 17 starting targets for a miner alone (T2.3.1: GA 0.85 and FGA 0.60) are **not met by this reference run**. The grouping failures are consistent with Drain's token-count routing and its sensitivity to variable leading tokens. The large cluster count, relative to 28 true groups, also shows substantial splitting. In the formatted profiles, the scorer expects formatter-generated dynamic tokens to be marked; the reference miner neither removes the formatters nor recognizes scalar values embedded in a JSON key/value token. Thus this is a raw-body baseline, not an assessment of a formatter-aware loader.

## Scope

- Generated SDK and OTEL evidence and three text profiles, but did not score any of those indexed paths. No production matcher, indexer, registry or structuring model was exercised.
- Used hand-authored Node/Swift scenario and synthetic skeletons, not actual extracted demo-app or open-source CallSites. No licensed external corpus was downloaded.
- Object-only shape grouping and the synthetic JSON-string SDK projection are covered by focused regression cases, not additional default fixture rows.
- This is one deterministic in-memory reference run, not the five-shuffle Drain/Brain comparison (T2.6.4). No throughput, memory, model-job, call-site resolution or field extraction scores were measured.
- The recipe for `make eval-grouping` is `python3 -B -m evals.grouping run`. This directory does not own the root Makefile.

## Verification

```sh
python3 -B -m unittest discover -s evals/grouping -v
```

All 34 tests passed in the focused run. See the tests for all metric definitions, deterministic generation, evidence isolation, typed/normalized/rendered/SDK-captured values, string-evidence precedence, formatters, object-only shapes, repeated-hole collisions, complete emitter coverage, Unicode NDJSON export/replay, exact grouping semantics, and reference Drain routing.
