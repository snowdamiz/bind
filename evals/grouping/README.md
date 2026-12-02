# Grouping evaluation (T2.6.3)

A dependency-free Python 3.10+ benchmark for [section 17](../../docs/plan/17-testing-evaluation.md#the-benchmark-is-generated-from-source-so-its-ground-truth-is-exact). It consumes [section 4 CallSite rows](../../docs/plan/04-code-analysis.md#callsite-fields) without an indexer or a running loader. The included Drain implementation is an evaluation reference, not the production Mesh miner.

From the repository root:

```sh
# Recipe for make eval-grouping:
python3 -B -m evals.grouping run

# Focused tests:
python3 -B -m unittest discover -s evals/grouping -v
```

The default run generates the corpus in memory and prints GA, PA, FGA and FTA independently for the three `mined` profiles. It does not impose a pass/fail threshold. See [REPORT.md](REPORT.md) for the measured baseline and caveats.

## Generate or supply a corpus

```sh
python3 -B -m evals.grouping generate \
  --callsites evals/grouping/callsites.json --seed 1729 --lines 4000 \
  --out evals/grouping/.build/corpus
```

`--callsites` accepts a JSON array, a `{"callsites": [...]}` wrapper, or one row per physical NDJSON line (Unicode separators inside JSON strings are not record boundaries). Required fields are `site_id` (UInt64 number or decimal string), `repo_id`, a 40-character `commit_sha`, `path`, `line`, `skeleton` and `holes`. It accepts the remaining section 4 fields as well; one commit per repo is required. The input's `skeleton_hash` is preserved but not used to group, as the production hash implementation is not part of this harness.

The defaults are 30 hand-authored CallSite rows and 28 distinct text skeletons spanning illustrative Node and Swift demo scenarios and additional synthetic cases. They are **not** extracted from real demo-app source: that source is not present here. All repo/commit identifiers and site IDs in the fixture are synthetic stand-ins. Supply indexer output from the actual pinned repos when available.

Generation:

- Identical message literal parts (including empty parts between holes) identify one template, independently of the emitting call site, as in section 4. Object-only sites, with no message and known `payload_keys`, instead group on their sorted source key names. The benchmark hashes these distinct kinds of shapes with SHA-256 for a local stable ID, not the loader's UInt64 hash.
- A seeded permutation assigns Zipf ranks. The fixed logical line budget first reserves one line per emitting CallSite, then allocates the rest in proportion to `1/rank`. Sites sharing a template are selected round-robin. A budget below the number of CallSites is rejected; the manifest reports the emitted-site count.
- Explicit `class_hint` wins, then recognizable type annotations, literal evidence and expression/name hints. A String annotation prevents weak numeric/structured name hints from changing the runtime type; prose hints may refine its text class. A string literal determines word versus free-text by its whitespace, not by its contents as identifier hints. A recognized `JSON.stringify(...)` expression has class `json`: normalized value is an object/array, rendered spelling is JSON, and SDK capture is the serialized string rather than a native object. All 11 hole classes are exercised by the default fixture, including variable-length text, quoted strings, balanced JSON and several timestamp forms. Expressions are never executed.
- The generator attempts to inject the exact next literal (when nonempty and not whitespace-only) into 2% of all generated distinct message-hole values, rounded to the nearest integer. It selects only compatible values so, for example, a number does not become arbitrary text. If a hole occurs repeatedly, every occurrence's next nonempty literal is considered, choosing the first compatible literal for injection and counting an observed match to any of them once per generated value. The manifest reports the target, candidate capacity, actual injections and all observed literal collisions. Custom corpora with insufficient compatible holes can fall below 2%; incidental matches can raise the observed count. Repeated references to a hole use the same value.
- A separate seeded permutation fixes arrival order. IDs use an independent permutation and formatter timestamps follow arrival order, so neither reveals the template-sized blocks used during generation. The eight projections reuse the exact same logical lines and field values. `run --shuffle-seed N` changes only arrival order for Drain, not the generated corpus. `run --no-mask` provides a masking-off run.

## Files

| File | Contents |
| --- | --- |
| `manifest.json` | Seed, record and template counts, emitted-site coverage, Zipf volumes, collision counters and variant list. |
| `callsites.json` | Pinned input index (supply to indexed conditions only). |
| `truth.jsonl` | One row per logical line: ID, template ID, exact repo/commit/site/location, normalized (`value`), rendered (`text`) and captured (`capture`) hole values, normalized and captured payload fields, injected hole numbers and literals, and token truth per variant. |
| `sdk.jsonl` | ID, bare string body, `tpl.strings`, `tpl.args`, and `callsite`. |
| `otel.jsonl` | ID, bare string body, and `attrs` with `code.file.path` and `code.line.number`. |
| `text-{bare,pino,prefix}.jsonl` | ID and the formatted string body. The runner may read the separate index. |
| `mined-{bare,pino,prefix}.jsonl` | ID and the same formatted string body, without index access. |
| `drain-mined-*.predictions.jsonl` | Only written by `run --out ...`; the reference miner's final predictions. |

The record files are evaluation projections of the section 6 RawRecord evidence, not complete gateway segments. For sites with a message, Pino-like bodies include the metadata fields, payload keys and an escaped `msg` string; bare and prefix bodies carry the reconstructed message only. The grouping unit for those sites (including object-with-message and args sites) remains the message skeleton, and all generated fields appear in truth. For payload keys colliding with Pino metadata, the raw JSON line can contain duplicate keys, as it can with a logger merging an object.

For object-only sites, the known top-level payload keys are sorted and form the grouping shape. Bare, prefix and OTEL bodies contain a canonical JSON object string with those fields (prefix adds its normal envelope); Pino includes those fields directly, with its metadata but no synthetic `msg`. SDK has the same canonical body plus a **synthetic** JSON-string interpolation: its literal parts contain the key names and JSON punctuation, and its args are serialized value fragments. This approximates the tier-1 evidence for benchmarking, not a claim that an object-only logger captures a message template in production. The input CallSite is preserved unchanged apart from ID/commit normalization. Object-only sites with unknown/empty payload key lists are rejected rather than silently grouped as an empty message. This is a top-level source shape projection, not full nested object path matching.

Do not pass `truth.jsonl`, `manifest.json` or `callsites.json` to a mined-condition predictor. A line ID is an opaque join key; the reference Drain path consumes only the ID and body and uses the ID only for exporting assignments.

## Scorer interface

The scorer accepts predictions independently of the miner. Each JSONL row has an opaque group ID and a per-line normalized token pattern:

```json
{"id":1,"group":"my-cluster-42","tokens":["request",null,"received"]}
```

Run it against an exported corpus:

```sh
python3 -B -m evals.grouping run --out evals/grouping/.build/corpus
python3 -B -m evals.grouping score \
  --variant mined/bare \
  --truth evals/grouping/.build/corpus/truth.jsonl \
  --predictions evals/grouping/.build/corpus/drain-mined-bare.predictions.jsonl
```

The token representation follows the loader's whitespace/comma/equals delimiters. A token is its literal spelling or JSON `null` for a wildcard. The ground truth is built from the literal and value render spans, not by searching rendered lines for their parameter values. A token containing any dynamic character is dynamic, including a joined literal/value token such as `42ms`. Multi-token values produce one wildcard per observed token. Formatter-generated time, pid, severity and payload values are dynamic; fixed envelope syntax and the fixed hostname are literal. This scores the raw formatted string, not an assumed formatter-stripped message. A literal `<*>` is not a wildcard.

With `Ng` ground-truth groups and `Np` produced groups:

- **GA:** sum of the sizes of groups whose line-ID sets are exactly correct, divided by all lines. Split and merged groups contribute no correct lines.
- **PA:** fraction of lines whose entire token sequence, including every literal and wildcard, is correct.
- **FGA:** `2*Nc/(Ng+Np)`, where `Nc` is the number of exactly correct groups.
- **FTA:** `2*Nt/(Ng+Np)`, where `Nt` counts exactly correct groups with correct token patterns on every member line. Fixed-length miners must match each line's observed token length; variable-length parsers can supply their expanded per-line patterns.

IDs are joined by value, not position. Duplicate, missing or extra IDs are errors. The scorer outputs all four rates and their underlying counts. The metric tests cover perfect renumbered groups, split and merged groups, incorrect parsing despite correct grouping, variable-length values, and invalid predictions.

## Reference Drain

`drain.py` implements the paper's fixed-depth token count tree and prefix routing with the starting parameters in the repo's research: depth 4, max children 100, similarity 0.4. Before routing it masks full-token numbers, UUIDs, hex, IPs and common timestamp forms (including multi-token timestamps). This is a Python lexical approximation of class masking, not a call into the Mesh parser. Digit-bearing tokens route through wildcard edges, and bounded child counts use a wildcard overflow edge. Groups evolve by wildcarding differing positions. Each predicted row uses its assigned cluster's final template, so the scorer does not mistake a provisional early template for its finished state.

This path deliberately passes raw formatted bodies to the miner. It does not unwrap JSON or strip prefixes; integrating the actual loader's formatter handling, text matcher, registry and structuring agent is separate work. There is no Loghub-2.0 download or external corpus here.
