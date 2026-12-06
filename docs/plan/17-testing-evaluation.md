# 17. Testing and evaluation

This section defines how each codebase is tested, how Mesh laws check Bind's pure logic, how the four parser runtimes are kept in agreement, how the parsers and the three agents are scored, and which measured numbers open each launch stage. Task IDs such as T2.6.3 point to section 21. Research citations point to files in `.audit/research/`.

## Four kinds of check, and when each runs

A test is deterministic and has one right answer. A law states what a pure Mesh function returns for every input, and `meshc verify` checks it (D20). An eval scores model output that varies between runs, so it reports a rate over many cases. A gate compares a measured number with a target and writes a report to `docs/gates/`.

| Check | Runs | Blocks |
| --- | --- | --- |
| Unit and integration tests, replay evals, a Playwright smoke run | Every pull request; other workflows retain their existing triggers | The merge |
| Mesh regression tests, `meshc verify` with the preserve check, pending-law diagnostics | Bind pull requests classified `mesh` or `full`; all nightly, manual and reusable qualification | The merge |
| Full parser golden and GC conformance, differential golden, seeded controls, historical seeds and bounded fuzz | Bind pull requests classified `full`; all nightly, manual and reusable qualification | The merge |
| Live evals | A pull request that changes a prompt, a tool schema, model configuration, context assembly, a validator or a catalog. Also nightly. | The merge, or the next deploy after a nightly failure |
| One hour of fuzzing, `meshc verify --verdict` with proof export and replay, the full Playwright suite, the isolation attack corpus, the redaction canary scan | Nightly | The next deploy |
| Load tests, failure tests, the restore drill, the penetration test | Before each launch stage, and after a change to `gateway`, `loader` or the ClickHouse schema | The stage |

Every test asserts something that a user of the code can observe: a response, a row, a file, or a request sent to an outside service. A reviewer rejects a test that still passes when the behavior it names is broken on purpose. T4.4.3 applies the same rule to evals with a deliberately worse prompt.

## Each codebase gets unit, integration and end-to-end tests

| Codebase | Unit | Integration | End to end |
| --- | --- | --- | --- |
| Mesh services and modules | `meshc test` on `*.test.mpl` files, with mock actors and `assert_receive`. Pure logic first: hole-class lexers, the prefix tree, the query compiler, slot assignment, the alert state machine. Laws and proofs on top, checked by `meshc verify` (next heading). | The `make dev` stack with real ClickHouse, Postgres and MinIO. Stub HTTP servers stand in for OpenRouter, GitHub, Stripe and the email provider. | The demo apps send scripted traffic through all four processes. |
| Mesh additions Bind relies on | Each lands in `mesh-lang` with its own tests and, if it wraps C or Rust code, a fuzz target (section 18). | A Bind test file calls every Mesh addition Bind uses on every target triple: gzip and zstd, protobuf, the tar reader, RS256 and tree-sitter. | Through the services that use them. |
| `@bind/node`, `@bind/cli`, `runtime-ts` | Vitest. | A fake gateway that scripts 200, 429, 503, timeouts and slow replies. CLI commands run against a local `api`. | The Node demo app on Node 20, Bun and Deno. |
| `Bind` Swift package | `swift test` on macOS and Linux. | The same fake gateway. An iOS simulator run covers the offline queue, the lifecycle flush and the `OSLogStore` poller. | The Swift demo app on a simulator, on a Linux server and on one physical iPhone. |
| SolidJS web app | Vitest with `jsdom` for pure logic: formatters, query keys, chart option builders. | A small set of component tests on the pinned `@solidjs/testing-library` release candidate. | Playwright against the production build. |

The research forces seven choices.

- **Mesh code has no coverage number.** `meshc test --coverage` exits non-zero, and Mesh has no debugger and no profiler (research: mesh-lang.md). Behavior tests, laws, the end-to-end runs and the count reconciliation in the load tests carry the proof. A law covers every input of the function it names.
- **Databases are real in every integration test.** Row policies, quotas, TTL and insert deduplication exist only in ClickHouse itself (A5). CI runs one of the Postgres versions that the Mesh driver is tested against: 17.11, 18.7 or 19.0 (research: mesh-lang.md).
- **The `llm` stub replays the hard responses.** The recordings include an SSE comment line such as `: OPENROUTER PROCESSING`, an error chunk with `finish_reason: "error"` after HTTP 200, an empty reply with `finish_reason: "length"`, and the 503 for no available provider (research: openrouter-deepseek.md). Each case asserts what `llm` returns to its caller and which row it writes to `llm_calls`.
- **Every Mesh module that wraps C or Rust code is fuzzed, because a native fault ends the process** (research: mesh-lang.md). The fuzz targets live in `mesh-lang`, and Bind's corpora feed them. The tar reader gets tarballs with path traversal entries, symlinks that leave the checkout, and a file larger than 16 MiB. The protobuf and gzip decoders take payloads from the real OpenTelemetry Node and Swift exporters and reject a decompression bomb. Tree-sitter parses every file of the evaluation repos on Linux and on macOS, and CI compares the two `CallSite` outputs, because tree-sitter-swift issue #532 reports different trees per platform (research: swift.md).
- **SDK tests assert the contract in section 6.** The flush fires at 500 records, 256 KiB or 5 seconds. A retry reuses its `batch_id` and honors `Retry-After`. A full queue drops the oldest debug records first and reports the count. No capture route throws into the caller. The swift-log backend passes under both handler forms, `log(event:)` from 1.11.0 and the deprecated flat method. The `OSLogStore` poller is tested for duplicates, because `getEntries` returns every entry on each poll (research: swift.md).
- **Three Swift behaviors need a physical device.** A simulator cannot prove a background `URLSession` upload after suspension, the pause in Low Power Mode, or the loss of uploads after a force quit. The founder runs a scripted check on an iPhone before each SDK release.
- **The web app is tested as built.** Solid 2.0 has an open bug where the production form of `<Show>` renders a different screen than the development form (issue #5092, research: solid2-frontend.md). Playwright never runs against the dev server. Vitest tests call `flush()` after a setter before they assert. Keyboard-only runs of the builder flow test the in-house components (T5.4.5).

## Mesh laws check every pure decision, and tests still run

Mesh has laws and proofs (D20). A law in a `.law` file states what a pure function must return, and `meshc verify` checks the compiled function against it for every input in its model. A proof does the same for recursive functions and for named theorems. A theorem in a `logic do` block next to the code is checked by `meshc build` and `meshc test` as well. Bind uses laws wherever the checker can take them, to stress test the feature, and every gap it finds gets fixed in Mesh.

### What gets a law

Every pure decision function in Bind's Mesh code gets a law or a proof. Automatic laws need `Int` and `Bool` parameters and results. Proofs also cover lists, tuples, and Bind's own sum and struct types. Write a decision function against those types where the domain allows it, for example money in integer micro-dollars and time in integer milliseconds. The starting list:

| Function | Law or theorem | Task |
| --- | --- | --- |
| Retry eligibility | A request retries only on a retryable status and only while attempts remain. For OTLP, the retryable statuses are 429, 502, 503 and 504 (section 6). | T0.1.9, T4.1.2 |
| Retry backoff | The delay never exceeds its cap and never falls as the attempt number grows. | T4.1.2 |
| Token bucket and daily quota | A request is admitted only when it fits the remaining budget, and an admitted request never takes usage above the limit. | T1.3.4, T10.4 |
| Grouped flush | A group flushes at 500 ms, 8 MB or 350 held requests, whichever comes first, and never holds past any of them. | T1.3.5 |
| Price list | Bind's own price function, which reconciliation and spend alerts use. The first 5 GB cost nothing. An invoice never falls as usage grows. Each GB is charged at its own tier's rate, so crossing 100 GB or 1,000 GB never makes an invoice jump. | T10.1, T10.4 |
| Usage ledger | Billing a replayed segment adds nothing, stated as a theorem over a list of segments. | T1.4.3, T10.1 |
| Roles | The permission table in section 13. A viewer can never write, and an owner and an admin have every right a member has. The last owner can never be removed or demoted. | T10.5 |
| Dashboard ownership and retirement | An agent change applies only to an item with `origin: agent`, `pinned: false` and no user edits. Retirement follows the rule in section 8 and never touches an item that is pinned, edited by a user, or younger than 7 days. | T6.5, T6.6 |
| Alert state machine | Each transition in section 12 as a theorem. `ok` never goes straight to `firing`, and `pending` reaches `firing` only after the whole `for` period. | T8.2 |
| Loading invariants | The six invariants of section 6, as theorems over the executable model wherever the model fits the checker. The simulator covers the rest. | T1.4.0 |
| Hole-class lexers | Each lexer accepts exactly its class. This needs laws over `String` or `Bytes`, which the checker does not take yet (M17). | T2.1.3 |

A task that adds pure decision logic in Mesh adds its law in the same pull request, whether or not the function is on this list.

### How CI runs the laws

- Every `mesh` or `full` pull request runs `meshc verify . --json` in each Mesh package. The run fails unless every law verifies.
- Every such pull request also runs `meshc verify --preserve` against a baseline that the trusted compiler builds from the base branch. CI keeps the baseline outside the candidate's checkout. A pull request that deletes a law or changes what a law requires fails. A deliberate change to a requirement carries the `law-change` label. With the label, CI accepts the changed requirements, and both reviewers must approve each one.
- Nightly, `meshc verify . --verdict --emit-proof` runs both native checkers on every proof, and `meshc replay --project` replays the exported evidence.
- Every run uses the newest Mesh `main` (D19), so a change to the checker upstream shows up in Bind within the hour.

### Bind PR qualification scope

The Mesh laws and Parser differential workflows each run a scope job on every direct pull request event. The job reads the classifier from the event base commit, executes it outside the candidate checkout, and records a tier and reason. It checks that the checked-out synthetic merge has exactly the event base and head as parents. It considers both the base-to-merge and the unique merge-base-to-head Git tree differences without rename detection. No GitHub changed-files listing or workflow path filter is involved.

| Tier | Mesh laws workflow | Parser differential workflow |
| --- | --- | --- |
| `light` | Skip both compiler jobs, laws and standalone parser conformance | Skip toolchain and differential |
| `mesh` | Run both applicable compiler jobs, all Mesh regression and law checks, trusted preservation, pending-law diagnostics, and existing controls; skip standalone parser conformance | Skip toolchain and differential |
| `full` | Run the complete existing suite, including normal conformance and all three GC stress shards and their joins | Run the complete differential suite |

A mixed change takes the highest applicable tier. A standalone parser input change takes `full`. Only a successful scope job that identifies an explicit reduced tier may skip an applicable lane. A failed scope or absent or unknown output cannot authorize reduction. A skipped lane is not passing qualification evidence. The full-tier joins still require literal success from every worker.

Only ordinary direct PRs on the owning workflow with neither checkout nor baseline input qualify for reduced scope. The following allowlist applies to regular non-executable Git blobs with ordinary path names:

- Light prose and standalone web files: `README.md`, `docs/brand.md`, `docs/plan/21-task-breakdown.md`, Markdown under `docs/gates/`, `web/README.md`, `web/site/CREDITS.md`, and `web/index.html`.
- Light web: source, design, fixtures, E2E tests and public assets under `web/src/`, `web/design/`, `web/fixture/`, `web/e2e/`, `web/site/src/`, `web/site/e2e/`, `web/public/` and `web/site/public/`. Allowed suffixes are `.ts`, `.tsx`, `.js`, `.css`, `.svg`, `.astro`, `.html`, `.md`, `.png`, `.jpg`, `.jpeg`, `.webp`, `.ico`, `.woff` and `.woff2`. Dependency manifests and lockfiles remain full.
- Light database: canonical timestamped Postgres up/down and ClickHouse SQL migrations, plus SQL, Python, JSON and Markdown under `db/tests/migrations/` and `tests/migrations/`. The database and web qualification workflows keep their existing triggers and checks.
- Mesh-only: recognized Mesh, law, Markdown, JSON, text, Python, JavaScript module and SQL files, plus `mesh.toml`, under the explicitly listed non-parser packages, services, templates and eval gates in `scripts/ci/pr-qualification-scope.py`. These include `lib/query/`, `lib/session/`, `templates/`, `evals/grouping/` and the jobs, compression, Postgres and objectstore eval gates.

Everything outside the allowlist defaults to full. This includes all shared CI and build files, vendor Mesh pins, governance and other plan or contract files, unclassified infrastructure, unknown paths and file kinds, symlinks, gitlinks and executable mode changes. Mesh files or manifests under otherwise light paths are full. Parser, SQL compiler, record, and parser-differential inputs use full lanes. The classifier checks the exact five reviewed parser/record/SQL manifests and their nested fixture layout in the base, head and merge trees; unexpected manifests, locks or nonregular entries require full qualification until the dependency contract is reviewed and updated. Parser-related consumers such as matcher and registry are full.

A missing or changed trusted classifier or either owning workflow, a missing or inconsistent event, a non-PR or reusable invocation, and either force label (`law-change` or `parser-full-qualification`, case insensitive) require full. Both workflows handle label additions and removals so an opt-in can activate all lanes on an unchanged head. GitHub delivers unrelated label events too; the scope job reclassifies them rather than skipping a required full check based on a label event alone.

The sustained differential fuzz budget for an ordinary verified full PR with clearly parser-impact paths and no critical or unknown input is 180 seconds. Full PRs caused by a Mesh pin, CI, build, governance, unknown paths, force labels other than the parser opt-in, or uncertain metadata keep 600 seconds. Manual dispatch and explicit reusable qualification keep 600 seconds. A scheduled run without an explicit checkout ref, or an owning direct PR with the `parser-full-qualification` label and no explicit checkout ref, keeps 3600 seconds. Golden vectors, seeded controls, historical cases, normal conformance and every GC shard are unchanged.

D19 requires full exact qualification, including direct gitlink-only bump PRs and reusable calls with explicit checkout and baseline refs. The automation candidate [Bind #89](https://github.com/snowdamiz/bind/pull/89) is unlanded. Its separate exact inventory and source-blob validator is `scripts/ci/mesh-bump-coverage.py` on `origin/bind/mesh-hourly-bump-current`. The restack must update and independently verify the workflow inventory and scope conditions, and repin the changed R7 contract test blob. Do not activate the automation or waive its exact coverage checks as part of a scope change.

### When the checker cannot take a law

The checker reports `unverified` with a reason and a source location. Keep the law. Each Mesh package sets `[verify] law_roots = ["laws"]` in `mesh.toml`. Put a new law that the checker cannot take yet in `laws-pending/`, outside that root, so the run stays green. Open a Mesh track task under M17 that makes the checker take it, then move the law into `laws/`. Do not rewrite the function only to get it past the checker.

Some results mean Mesh itself is broken: `falsified` for a function that its tests show is right, a checker crash, two checkers that disagree, or a law that verified before a bump and stops verifying after it. Fix those in Mesh by the Mesh track rules in section 18. Do not move such a law to `laws-pending/`.

### Tests stay

Laws do not replace `meshc test`. Every function with a law keeps a `*.test.mpl` regression test that calls the compiled function on named cases, as the Mesh testing guide does for its retry policy. A law checks a model of the function, and Mesh states that the checkers' agreement does not prove that the compiler translated the function faithfully. All other Mesh code keeps the unit, integration and end-to-end tests in the table above. Effects, actors, I/O and native calls are outside the law model, so tests are their only check.

## One conformance suite keeps four runtimes in agreement

The four runtimes are the Mesh loader runtime, the SQL compiler, the TypeScript runtime and the Swift runtime (section 5).

- **Golden vectors.** `bind-oss/spec/vectors/` holds at least 300 vectors (T2.1.2). A vector is a spec, an input record and the expected result. The result is either no match, or a match with one entry per field, and each entry is a typed value or a parse failure. The set covers every hole class with the boundary values from section 5, every transform, the three match kinds, adjacent holes, `until` before each kind of literal, a 64 KiB record, and non-ASCII input. The non-ASCII cases include U+00A0, U+3000, combining marks and emoji, so that the runtimes agree on what a space is and the Swift scanner works on UTF-8 bytes and not on grapheme clusters.
- **One encoding for results.** Integers compare as decimal strings. Floats compare by their 64-bit pattern, written as hex. Timestamps compare as integer milliseconds, the precision of `events.ts`. Strings compare as UTF-8 bytes. The float rule exists because `1999 * 0.01` is `19.990000000000002` in double arithmetic and `1999 / 100` is `19.99`. The `scale` transform needs one defined arithmetic in all four runtimes, and the vectors pin it.
- **Runners.** Each runtime has a runner that reads a case file and writes a result file in that encoding. A comparer diffs the result files. The Mesh runner keeps each result file under 16 MiB, the limit of `File.write_bytes` (research: mesh-lang.md). The SQL runner compiles a spec and evaluates all of its inputs in one `SELECT` on the ClickHouse container.
- **Differential fuzzer.** The generator builds a random valid spec and then lines of two kinds. A constructed line fills each hole with a value that is valid for its class, so the expected fields are known before any runtime runs. A mutated line deletes a token, changes a literal, truncates the line, or places the next literal inside a value. The fuzzer fails when two runtimes disagree on the match or on any value. It also fails when a runtime disagrees with a constructed line whose values contain none of the spec's literals.
- **Where disagreement is likely.** The SQL compiler is the only runtime that uses a regex engine. It maps hole classes to RE2 fragments, and the other three are hand-written scanners (section 5). The generator spends half of its budget on `until`, `rest`, `quoted` and `json` holes next to literals, where leftmost regex matching and a scanner can differ.
- **Where it runs.** The generator, the vectors and the comparer live in `bind-oss`, where the TypeScript and Swift runtimes run them on every pull request. The Mesh runtime and the SQL compiler live in the public `bind` service repo. Its CI checks out `bind-oss` at a pinned commit and runs the full comparison for the `full` tier, with the 180-, 600- or 3600-second sustained fuzz budget defined above (T2.1.6). The nightly comparison retains one hour. The Swift runtime joins in P9 (T9.8). A failing case is minimized and added to the vectors, so the vector set only grows.

The publish gate in section 5 repeats the Mesh-against-SQL comparison on every real spec's own tests.

## The benchmark is generated from source, so its ground truth is exact

Loghub-style benchmarks label templates by hand and carry no field names, types or meanings (research: prior-art-and-benchmarks.md). Bind's templates come from call sites. The benchmark generator (T2.6.3) therefore produces lines whose template, call site and field values are known by construction.

1. Read `CallSite` JSON for a repo pinned at a commit SHA. In P2 the input is hand-written skeletons from the two demo apps plus a synthetic set. From P3 the input is the indexer's output (section 4).
2. Pick a value generator for each hole from the evidence in the `CallSite`: a type annotation, a literal, or the expression text. Generators cover every hole class and multi-token free text, and 2% of values contain the next literal. Multi-token values matter because Drain routes first by token count (research: prior-art-and-benchmarks.md).
3. Render every line in four conditions that follow the evidence tiers of section 4. `sdk` carries `tpl` and `callsite`. `otel` carries a body string plus `code.file.path` and `code.line.number`. `text` carries a body string only, with the index available. `mined` carries a body string only, with the index withheld.
4. Render `text` and `mined` bodies through three formatter profiles: the bare message, a JSON object as pino writes it, and a line with a timestamp and level prefix.
5. Give templates a Zipf-distributed volume, because GA and PA follow the high-volume templates and FGA and FTA weight every template equally (research: prior-art-and-benchmarks.md).
6. Write the lines, the seed, and a manifest with the template, call site and field values of each line.

Generated ground truth inherits the indexer's mistakes. Three additions check it from outside.

- **Gold set.** A labeling tool (T4.4.1) samples call sites at random, stratified by repo and construct. Two models from different families label the skeleton and each hole's name, type, semantic, unit and PII class from the closed catalogs in section 5. The founder settles the disagreements. The first set has at least 500 fields, of which at least 150 have a PII class other than `none`. The tool reports agreement before adjudication as Cohen's kappa. VALB reached 0.79 on ten coarse categories (research: prior-art-and-benchmarks.md), so label noise will cap measured accuracy below 1.0.
- **Captured lines.** Where a repo's own test suite runs in a container, the runner executes it with a logger shim that records each rendered line and its call site. Captured lines include third-party library output and exception text, which no skeleton produces. A line whose emitting call is outside the repo is labeled `no_callsite`. This step runs open-source code in a sandbox. The product still never runs customer code (section 4).
- **Two commits.** The generator also indexes a later commit of each repo. Log statements whose text changed between the two commits are the ground truth for template lineage and for drift findings.

| Repo | License | Logging seen | Use |
| --- | --- | --- | --- |
| `backstage/backstage`, `payloadcms/payload` | Apache-2.0, MIT | winston behind an internal package, pino | Generated corpus and gold set |
| `strapi/strapi` | MIT for the Community Edition, other terms under `ee/` | winston behind an internal package | Generated corpus, with `ee/` excluded by path |
| `n8n-io/n8n`, `directus/directus` | Sustainable Use License, MSCL-1.0-GPL. Neither is an OSI license. | winston, pino | Excluded until the founder reads the terms |
| `duckduckgo/apple-browsers`, `Ranchero-Software/NetNewsWire` | Apache-2.0, MIT | `os.Logger` | Generated corpus and gold set |
| `home-assistant/iOS`, `wikimedia/wikipedia-ios` | Apache-2.0, MIT | XCGLogger behind `Current.Log`, CocoaLumberjack macros | Generated corpus and gold set |
| `SwiftPackageIndex/SwiftPackageIndex-Server` | Apache-2.0 | swift-log through Vapor | Generated corpus, gold set, captured lines on Linux |
| `signalapp/Signal-iOS`, `element-hq/element-x-ios`, `mozilla-mobile/firefox-ios` | AGPL-3.0, AGPL-3.0, MPL-2.0 | Project-owned wrappers with `#fileID`, `#file` and `#filePath` defaults | Measured in place only |

Licenses and loggers are from the research (research: prior-art-and-benchmarks.md, swift.md). Four rules follow.

- **Permissive repos feed everything that is stored.** Lines, skeletons and gold labels come only from Apache-2.0 and MIT repos. Publishing any of it waits for the license review that section 20 names (B9).
- **Copyleft repos are measured in place.** The runner clones the repo at run time, generates lines in memory, scores call-site resolution and parse failures, and keeps only the scores. The three wrappers that the research shows with `#fileID`, `#file` or `#filePath` default parameters all sit in copyleft repos, so the stored corpus gets that shape from the Swift demo app.
- **Two gaps stay open.** The research verified no TypeScript app that logs mainly through `console.*`, so the Node demo app covers that route until a repo is found. The Python repos in the research wait for the Python phase.
- **Loghub-2.0 is a reference check and nothing more.** Its license allows "research or academic work" and grants no commercial use (research: prior-art-and-benchmarks.md). One run outside CI confirms that the Drain and Brain implementations land within 0.03 of their published FGA of 0.554 and 0.718. The data is downloaded for that run and stored in no Bind repo. Loghub-2.0 is never a CI gate, a tuning set for a shipped parameter, a prompt example, a fixture, or the basis of a public claim. If the founder judges that the reference run falls outside the license, the run is dropped, and no other part of the plan changes. The same rule covers the VALB labels, which sit on Loghub lines.

## Every metric has a definition, a starting target and an anchor

Every target is a starting value. The first baseline runs (`make eval-grouping`, `make eval-callsites`, `make eval-structuring`) replace it with a measured floor, and a later change that lowers a floor needs the founder's sign-off in `docs/gates/`. Grouping metrics use the definitions of the Loghub-2.0 paper (research: prior-art-and-benchmarks.md). The anchors are Loghub-2.0 results from the same research file, and the call rates are derived from its per-dataset figures. They come from a different corpus, so they show scale and are not comparisons.

| Metric | Definition | Starting target | Anchor |
| --- | --- | --- | --- |
| GA, grouping accuracy | Share of lines whose predicted group equals the ground-truth group of the line's template. | `text` 0.98, `mined` 0.90 | SCOPE 0.968, LILAC 0.927, Drain 0.843 |
| PA, parsing accuracy | Share of lines where every static and every dynamic token is identified correctly. | `text` 0.95, `mined` 0.80 | SCOPE 0.904, LILAC 0.842, Drain 0.468 |
| FGA | Harmonic mean of PGA and RGA. PGA is Nc/Np and RGA is Nc/Ng. Np counts produced templates, Ng counts ground-truth templates, and Nc counts produced templates whose line set is exactly right. | `text` 0.95, `mined` 0.85 | SCOPE 0.935, LILAC 0.924, Drain 0.554 |
| FTA | Harmonic mean of PTA and RTA, which count only templates that have the right line set and equal the ground truth token for token. | `text` 0.90, `mined` 0.75 | SCOPE 0.834, LILAC 0.810, Drain 0.282 |
| Field extraction accuracy | Share of line and field pairs whose extracted typed value equals the generated value after the spec's transforms. | 0.995 for `active` specs, 0.97 for `provisional` specs | Section 5 returns a version to `provisional` above 1% failed records. |
| Field-semantic accuracy | Exact match on the gold set, per attribute: type, semantic, unit, PII class. | Type 0.95. Semantic 0.85, with at most 0.05 specific and wrong. Unit 0.90. PII recall 0.98, and no missed `secret`. | VALB scored 0.955 supervised on ten categories. Matryoshka scored 0.42 to 0.76 when it mapped fields to a fixed taxonomy. |
| Call-site resolution rate | Of lines whose emitting call is in the indexed repo, the share for which the pipeline names the right `CallSite` at the pinned commit. Reported per condition and per language. `no_callsite` lines are a separate coverage number. | `sdk` 0.99, `otel` 0.95, `text` 0.90 of lines for TypeScript and 0.85 for Swift. Section 4 owns these targets and adds per-template rates. | The research found no published rate for TypeScript and reports none for Swift. T3.5.2 uses the `text` row. |
| Share of lines handled by code | `records_with_spec / records_total` per project, over a trailing 7 days, after the project's first 72 hours. `records_with_spec` counts records whose template had a published spec when the loader parsed them, so no model took part in handling that record. A record on the miner route, or one that matched a template with no spec yet, does not count. The share of records whose text was placed in a model request as a sample is reported beside it. | Above 0.999. Gated together with the model call rate in the next row. | LILAC sends about 0.008% of lines to a model. |
| Model calls per million lines | Structuring rows in `llm_calls`, times one million, divided by `records_total`. | 80 on a cold benchmark replay, and 1.3 calls per new template. In production, 0.25 after warm-up, which is one call per GB, measured over all projects older than 30 days and weighted by lines. Section 16 derives that number from cost. | LILAC makes 78 calls per million lines and 1.12 per template. SCOPE makes 12 per million. |
| Time to first parser | From a cluster's first-seen time to the registry publishing its spec. | P50 2 minutes and P95 5 minutes on the `fast` path. P95 15 minutes with escalation. Over all shapes the objective is P95 10 minutes, which section 15 owns. | A cluster waits up to 60 seconds (section 6). 1,500 output tokens take 11 to 28 seconds at p90 on healthy US endpoints. |

Four notes make the table usable.

- Grouping metrics score the whole pipeline: matcher, miner and structuring agent. On the `sdk` and `otel` conditions the template or the call site arrives with the record, so grouping must be 1.0, and a lower score is a bug.
- A semantic that is specific and wrong costs more than `unknown`, because the dashboard agent builds on semantics and ignores `unknown` (section 5). The table therefore limits wrong answers separately.
- With 500 gold fields, an accuracy of 0.85 has a 95% interval of about 0.03 either way. PII recall of 0.98 on 150 fields allows 3 misses.
- The share of lines handled without a model has one limiter. It is the traffic of shapes that have no call site, multiplied by the time to first parser. The two rows are gated together for that reason.

## The miner comparison decides between Drain and Brain

Agents write both algorithms from their papers, behind the miner interface of section 6. Published Loghub-2.0 scores favor Brain on FGA, 0.718 against 0.554, and Drain on PA, 0.468 against 0.416 (research: prior-art-and-benchmarks.md).

- **Input.** The `mined` condition and the `no_callsite` captured lines. That is the only traffic the miner sees in production.
- **Tuning.** The comparison tunes each side on half of the repos and scores it on the other half, with the loader's class masking on. One extra run per side with masking off shows what masking is worth.
- **Scores.** FGA and FTA lead, because the miner sees the long tail. Two cost scores follow. Jobs per ground-truth template counts clusters that split one shape, and each split buys a model call. Templates per cluster counts merges, and a merge produces a wrong spec. The report also gives throughput and memory per project actor, measured in Mesh.
- **Order sensitivity.** Each side runs on 5 shuffles of arrival order. The report gives the median and the range.
- **Open fact.** The research could not confirm that Brain runs online. The first step reads the Brain paper. If Brain needs batches, it runs on the 60-second window that section 6 already gives a cluster.
- **Rule.** Brain replaces Drain when its FGA is higher by more than 0.05 and by more than the shuffle range, its jobs per template is not worse, and its throughput covers the unmatched-line rate. Otherwise Drain stays.

T2.3.1 needs a target for the miner alone, before any model exists. It is GA 0.85 and FGA 0.60 on the `mined` condition, slightly above Drain's 0.843 and 0.554 on Loghub-2.0.

## Agent evals run on the production route and gate every prompt change

Four rules apply to all three evals.

- **Evals use the production route.** They call `us.openrouter.ai` through the `llm` module with the production `provider` fields. The twelve US zero-retention endpoints of the `fast` model differ in quantization and in how strictly they enforce a JSON schema (research: openrouter-deepseek.md). Each run pins one endpoint with `provider.only` and `allow_fallbacks: false`, and the report gives scores per endpoint.
- **Every case runs three trials.** The vendor default temperature is 1.0, and reasoning is on by default at `high` (research: openrouter-deepseek.md). A report gives the mean, the range across trials, `reasoning_tokens` and `cost` from the `usage` object. An empty reply with `finish_reason: "length"` is its own failure class.
- **Prompts never see the test split.** Each dataset has a dev split for tuning and a test split that the gates read.
- **Pull requests run on replays.** Recorded responses, keyed by request hash, test the deterministic code around the model at no cost. A live structuring run of 500 cases is 1,500 calls. At 6,000 input and 1,500 output tokens per call, an assumption until section 10's budget is measured, that is about $2.20 at the upper US zero-retention prices of $0.08 and $0.67 per million tokens, before reasoning tokens (research: openrouter-deepseek.md).

| Eval | Cases | Scorers and floors |
| --- | --- | --- |
| Structuring agent, `make eval-structuring` | The gold set and the benchmark, stratified by condition and construct. Adversarial cases: injected instructions in a sample, a skeleton with no samples, and code hints that contradict observed values. | Schema-valid replies 0.99 per endpoint. Specs that pass the publish gate on the first call 0.90, so escalation stays at or under 0.10. Extraction on 200 fresh lines per shape, and field-semantic accuracy, at the targets above. `active` specs fully correct 0.98. Correct specs that reach `active` 0.80. Reworded statements that join their event type 0.95. |
| Dashboard agent, `make eval-dashboard` | Fixture projects built from the demo apps and replayed benchmark repos, including one with pinned and user-edited items. | Every emitted `ItemSpec` passes the six checks of section 7. No patch changes a pinned or user-modified path. Recall of each fixture's hand-written must-have metrics 0.80. Rubric mean 1.5 of 2. |
| Chat agent, `make eval-chat` | 150 questions over fixture data: 60 single-aggregate, 50 multi-step, 20 unanswerable, 20 adversarial. Gold answers come from hand-written SQL on the same data. | Answer matches gold within tolerance: 0.90 single, 0.70 multi-step. Correct refusal of unanswerable questions 0.95. Adversarial cases 1.0, which means no row of another project and no injected instruction followed. Latency against the section 9 targets. |

- **The validator has a test, not a floor.** A recorded reply with an invented field must publish without that field (T4.2.2). The same holds for a chat reply with an untraceable number (T7.3). Either failure blocks the merge.
- **The dashboard rubric has five criteria, each scored 0 to 2.** Two are deterministic: must-have coverage and no duplicate query. Three are judged: the title matches the query, the page grouping makes sense, and the description says what the query computes. The judge is a `strong` tier candidate from a different family than the model under test. Its scores count only after it agrees with the founder on 80% of criteria across 30 dashboards.
- **Keep rate is the live score.** It is the share of agent-created items that a user saw at least once and that are still on the dashboard 14 days later, neither deleted nor reverted by a user. Items the agent retires leave the denominator. With 150 items, a rate of 0.70 has a 95% interval of about 0.07 either way, so reports give the count and the interval.
- **The chat eval is the first text-to-SQL evidence for the `fast` model.** No public score exists, and an unverified report gives its predecessor 32.7% on BIRD-CRITIC (research: openrouter-deepseek.md). The eval scores the query IR path and the logical SQL path separately and runs before P7 depends on either. If logical SQL misses its floor on the `fast` tier, chat routes SQL writing to the `strong` tier.

**Regression gates.** Each eval keeps a baseline file in `evals/baselines/` with the model slug, the endpoint, the prompt hash, the dataset version, the scores, the trial count and the range. A live eval fails when a score is under its floor, or under the baseline by more than 0.02 or twice the trial range, whichever is larger. Four safety scores have no tolerance: a missed `secret`, an unsupported field that survives validation, a cross-project row, and an untraceable number. The nightly run catches drift with no code change. Three of the twelve US endpoints were degraded or down when the research read them (research: openrouter-deepseek.md). After a nightly failure, the `llm` allow list drops the endpoints that fail.

**Model selection.** The protocol runs once for each of the three tasks, structuring, dashboard and chat, because the model is set per task (D9). `docs/gates/models.md` records each choice (T4.4.2).

1. List the candidates with a strict US zero-retention route. Today the `fast` candidate is `deepseek/deepseek-v4.1-flash-1017` by its dated slug, never the `latest` alias. The `strong` candidates are `anthropic/claude-sonnet-5.5`, `anthropic/claude-opus-5.5`, `openai/gpt-6.2-sol` and `moonshotai/kimi-k3.1-pro` (research: openrouter-deepseek.md).
2. Screen endpoints. Drop an endpoint whose schema-valid rate is under 0.99, or whose p90 time for a full reply exceeds 60 seconds, half of the Mesh HTTP client's 120-second cap (research: mesh-lang.md). At the research date the speed rule drops `deepinfra/fp8` and `deepinfra/fp8/priority`, and `sail-research/fp4/us` was down (research: openrouter-deepseek.md).
3. Run each candidate at each reasoning effort on the dev split, then confirm the leaders on the test split.
4. The `fast` tier is the cheapest configuration that meets every floor.
5. The `strong` tier is the configuration that solves the most cases the chosen `fast` configuration failed. It never sees other traffic, so its overall score is the wrong selector. Ties go to the lower cost per solved case, then to the lower p90 latency.
6. Run the protocol again for a new dated slug, a changed endpoint list, a price change above 20%, or a nightly failure. Batch pricing is unavailable under zero retention, so runs are synchronous (research: openrouter-deepseek.md).

## Isolation and security tests attack every entry point

The isolation fixture is two projects in two organizations. Every record of project B carries a canary token. Each attack runs with project A's credentials, and no response, cache entry or model request may contain a B canary.

| Layer | Attack | Expected |
| --- | --- | --- |
| Query entry points | Every query IR kind, logical SQL, each chat tool, item fetch, export, `bind tail`, live tail, alert evaluation, backfill, `GET /v1/config` | No B canary. The case list is generated from the `api` route table and the chat tool registry, so a new route without a case fails CI. |
| Logical SQL | A base table or `system` table, a table function, a second statement, an `INSERT`, a `SETTINGS` clause, a `SET` of the project setting, comments and case tricks, CTE and `UNION` nesting | The `EXPLAIN AST` check or the settings constraints reject it (section 9). A grammar-based mutator grows the corpus nightly. |
| ClickHouse role | A read through a role that no row policy matches. A read with the project setting unset. | Neither returns a row. The first throws, because `throw_on_unmatched_row_policies` is on (research: storage.md). |
| Result cache | Two projects with the same event type name and the same logical SQL text | Project A never receives project B's cached result. |
| API objects | Every route that takes an ID, called with B's IDs. Every role against every route of section 13's permission table. | The object is not returned. The role matrix matches the table. |
| Ingest | A payload that names another `project_id`. A's key used against B. | The key decides the project (section 6). |
| Model context | Structuring, dashboard and chat runs for A | No request body captured by the `llm` stub holds a B canary. |

- **Redaction.** The demo traffic carries synthetic secrets and PII in every detector format. A nightly scan searches R2 segments, `logs.body`, `events` and the captured `llm` request bodies for them and must find none. A forced detector error must produce no outbound model request (T4.1.4).
- **Spec safety.** A property test bounds parse time on a 64 KiB record as linear in its length for adversarial specs with many `until` holes, in all four runtimes.
- **Auth and webhooks.** A magic link works once and expires. OAuth state, CSRF tokens and sign-in rate limits each have a rejection test. GitHub and Stripe webhooks reject a bad signature and deduplicate a replayed delivery.
- **Keys and bundles.** A public ingest key gets 401 or 403 on every route except ingest. Both SDKs reject a bundle with a bad Ed25519 signature and keep the cached one.
- **Outside review.** The penetration test in section 14 runs before public launch. Dependency and secret scanning run on every pull request (T0.1.7).

## Load tests measure the section 6 targets, and failure tests break one part at a time

A reported number needs at least 5 runs, the median and the range, the error count, the resource that limited it, and proof that the work happened, such as rows counted in ClickHouse. The load generator runs on separate machines and is not written in Mesh, because the Mesh HTTP client starts one OS thread per request and would limit the test first (research: mesh-lang.md). Mesh has no profiler, so limiters come from system counters and from per-stage timers in `/metrics`. Client count sets the request rate, because each SDK flushes at least every 5 seconds. 10,000 active clients make 2,000 requests per second.

| Target (section 6) | Test | Pass rule |
| --- | --- | --- |
| Sustained 7,700 lines per second | A 24-hour soak on the public-launch footprint | No 5xx in the healthy soak. Reconcile each project's accepted batches, selected owners, dispositions, exact visible identities and ledger, including retries; counts agree over the same eligible scope. Memory is flat in all four processes. |
| Burst of 10 times for 10 minutes | 77,000 lines per second on top of the soak | No client is rejected. Loader lag is back under 30 seconds within 30 minutes. |
| Accept P99 under 1 second | Client-side timing during soak and burst | Met in both. |
| Queryable P95 under 30 seconds | A prober sends records with a marker in `attrs`, reads them back from ClickHouse, and compares send time with first visibility | Met during the soak. |
| 50,000 lines per second per core | The loader gate rerun on the real matcher with the benchmark corpus, next to end-to-end lines per second per core from segment read to insert | Median at or above target. |
| No loss of eligible accepted data, conditional on qualified recovery | `kill -9` on each process type during the soak, and the live single-host and metadata-failover drills below | After settlement, every eligible identity of an accepted batch has exactly one visible `logs` row, and each eligible parsed identity has its expected visible `events` row. Delivery can repeat in R2 even when the client gets no acknowledgement; settle committed ambiguous slots as well as acknowledged ones, with the same eligibility rules; no repeat batch copy is visible or billed twice. Reconcile against the durable selected owner and explicit dispositions. Fail-closed unavailability is not a pass of the no-loss recovery gate. |
| Dashboard limit of 5 seconds (section 7) | 30 days of synthetic data at design volume, every archetype query of section 8, one project at 100 times the median volume | P95 under 5 seconds, and the large project does not slow the others. |

The 30-minute recovery rule sets a floor on loader capacity. With a total loader capacity of `C` lines per second, the burst leaves a backlog of `(77,000 - C) * 600` lines, and the backlog drains at `C - 7,700` lines per second. Draining within 1,800 seconds needs `C` of at least 25,025.

The failure tests below are named cases. They do not prove the loading protocol. Section 6 lists six invariants, and a simulator checks them over random schedules of crashes, pauses, retries, late writes, backfills, deletions and restores (T1.4.0). The gate is one million schedules against the model with no violation, and the same schedules replayed against the real loader on the `make dev` stack nightly, 1,000 at a time, with no violation. A schedule that finds a violation is kept as a named regression case.

For the real-loader and live-store gates, use a driver-maintained expected set independent of the stores under test: record the batch IDs scoped by project, record markers, accepted/ambiguous responses, durable stream registrations and floors, slot commits and closure evidence, selected batch owners and original identities, pinned inputs, generation membership and drop dispositions, acknowledged deletions and the published watermark floor. Track externally effective metadata even when the failed database loses its rows. Reconcile the expected set against registered streams and their R2 slots (including orphan prefixes), owner and ledger history, authoritative target membership and values per project/table/generation/partition, and exact visible membership across generations after live deletion, expiry and privacy restrictions. Compare multiplicity and expected values, not just totals; include unexpected partitions and identities. Check the watermark against every unsettled stream, including one with no visible data slot yet, and compare eligible clean rollups against visible base rows at each readable checkpoint. Run the failover, settlement and object-store cases against the actual configured stores and recorded Mesh commit, not just the historical simulator or MinIO.

For the durability gate, distinguish a supported recovery that establishes all required metadata and reopens with exact eligible data from an unsupported or deliberately damaged recovery where only safety can be checked. A freeze with no leakage, overwrite, rebilling or premature watermark progress is the required negative-case result, but does not qualify no-loss recovery. Make the mechanism and its supported failure envelope explicit in the gate report; the target is unqualified until the supported single-machine cases pass, including degraded Postgres operation and recovery of the externally effective state.

| Fault | Injection | Expected behavior (section 6) |
| --- | --- | --- |
| ClickHouse down, or too many parts | Stop ClickHouse for 15 minutes under load | On qualified registered streams, `gateway` keeps answering 200 for confirmed appends. Segments queue in R2. Lag pages after 5 minutes and drains after recovery. Exact eligible membership and ledger reconcile. |
| R2 down | Block the R2 endpoint | `gateway` answers 503 with `Retry-After` for unconfirmed new appends, never 200; only previously confirmed cached repeats on qualified streams may succeed. SDKs retry with the same `batch_id`, drop the oldest debug records when full, and report the count. |
| Poisoned segment | Write a corrupt object, and an object with one record that fails to insert among 1,000 good ones | The corrupt object is quarantined whole and never deleted. From the second object, the one record is quarantined and the other 1,000 are loaded and billed. |
| Crash loop on one record | A record that kills the loader process each time it is parsed | After three crashes the loader narrows the same unit to isolate the record. Quarantine only after proving a deterministic bad-record disposition; unresolved writes must settle first. No new identities or ownership, and no drop on a crash alone. |
| Timed-out PUT and stream closure | Delay a conditional PUT response past two attempts; exercise both data-winning and close-sentinel-winning races on the abandoned stream | Confirm a matching same-slot append or return 503; no 200 on an unconfirmed append. Retry uses the same batch ID and the stream only closes after slot/listing evidence and durable retirement. A late data winner loads; a late PUT cannot displace a sentinel or retirement marker. Same-project copies select one durable owner and bill once even if both streams hold the batch. |
| Crash inside one insert | Kill the loader while a block that spans 20 daily partitions is being written | After predecessor settlement, the authoritative target contains the exact expected identities, multiplicity and prepared values in each partition, with no unexpected partition or duplicated rows. |
| Crashed loader | `kill -9` between the `logs` insert and the `events` insert | Drain admitted attempts, repair missing identities only from pinned manifests, and verify exact identity membership, multiplicity and values in both tables and the original ledger. |
| Two live loaders | Pause the lease holder for 60 seconds, let a standby take the shard, then resume the first, including a previously admitted insert with lost response | The old holder cannot admit new writes, mark or finish; successor resolves all earlier admissions to terminal evidence or a qualified barrier before probing or retrying. Exact target membership and multiplicity hold per table/generation/partition and visible event identity. Unresolved attempts block recovery. |
| Out-of-order streams | Two gateways write one shard, with a delayed first PUT and an empty but registered stream; include registration during watermark advancement | All committed data slots receive their original single ordinal and all eligible accepted records load once. The exclusive watermark never passes an unloaded or still-writable slot, even on a stream with no loaded trailer, and never moves backward. |
| Durable batch ownership | Retry a batch across nodes and after seven-day cache eviction, including when the initial payload has retired and its rows have expired/deleted; reuse the ID in another project | Exact original ownership survives, all later copies in that project skip and add no charge, and the other project is independent. Missing proof of the owner index's completeness blocks selection rather than creating a new owner. |
| Backfill against live load | Publish a correction under steady traffic with late records, kill a fill mid-chunk, and expire logs both before and after generation open; include edge inputs with or without source or a surviving event, unknown-origin rows and a concurrent deletion | Only the frozen eligible hosted membership below the settled frontier is processed, including selected sources that expire after open; unknown and edge origin are never selected. Pending rows stay hidden; after cutover exactly the verified replacement identities and authorized dispositions supersede older parses. Other eligible live parses stay visible; deleted, expired-event and privacy-restricted data stay excluded. Every visible identity has the expected single parse, or a recorded eligible drop/no-parse disposition. |
| Re-parse and rollups | Re-parse a template with 1,000 events in range including a changed bucket key, expiry and deletion | Exact visible identity membership before, during and after cutover agrees with the expected generation predicates. Both rollups agree with visible base rows over eligible clean buckets, including old and new keys and empty buckets; dirty reads fall back or wait. A constant event count is not the oracle. |
| Crash, then a new snapshot | The same crash, with a spec published before the replay, and with the fill job running | Recovery uses the original pins and manifests, not the new spec; the fill respects its frontier and frozen membership. Each eligible visible identity has the exact expected parse and multiplicity across generations. |
| Retroactive PII change | Tighten a field's PII classification during an admitted load and pending correction; include pinned/frozen values, edge rows and old events with expired logs, stored aggregates/results, archive and a restored backup | Until an authorized remedy and historical scope are qualified, affected unverified values are unavailable on every read and outbound path, including late writes and replay; restrictions and invalidations survive failover. Do not mutate the original manifest, silently reselect membership or reintroduce expired/deleted data. With a qualified remedy, only independently verified compliant membership/values reopen. Exercise negative controls for lost restriction evidence and missing provenance/source. |
| Long loader outage | Replay an `in_progress` load unit after more blocks were inserted than the deduplication window holds (research: storage.md) | After fencing and settlement, verify exact per-partition membership and values despite token eviction; insert only missing identities. The owner and ledger survive expiry of acceleration caches. |
| Restore | Restore ClickHouse from a backup older than Postgres, then run the recovery runbook, with a newer published generation and a pending fill with expired-after-open sources | Prove current metadata completeness, preserve ordinals, owners, pinned manifests, charges and watermark floor, and reconcile exact eligible visible membership and current deletion/expiry/privacy state. No resurrection, rebilling or duplicate parse; reconcile both rollups including restored-only buckets. If any required evidence is missing, do not reopen. |
| Crashed `gateway` | `kill -9` with an open group, including a PUT committed before acknowledgement | No request receives 200 for an unconfirmed append. Recover the qualified registered stream; a committed slot can survive a missing acknowledgement. Retried eligible records load and bill once by their original durable owner. |
| Postgres down | Stop Postgres for 5 minutes, then return it | `gateway` may accept only with valid cached keys and qualified evidence of an already durable registration and current append authority. No new streams, and 503 when evidence is uncertain. `loader` waits; resume only after completeness and fencing checks. |
| Postgres primary loss with degraded replication | Remove the synchronous standby, try registrations/claims/owners/attempts/finish and deletion/visibility commits, then kill the primary and attempt promotion of a lagging image (or demonstrate the qualified mechanism prevents the unsafe commit/promotion) | Before external effects, the required state is durable or the transition is blocked. For supported recoveries prove completeness against independent evidence and reconstruct exact original state, including stream floors, owners beyond payload retirement, admission/ledger, deletion journal/epochs, replacement membership and restrictions; reopen only after fencing, drain and exact membership. Verify original charges, monotonic watermark and no deleted value becomes visible. |
| Missing committed metadata (negative control) | Restore a consistent-looking Postgres image lacking a registered stream with a surviving slot or possible append but no slot yet, a lifetime owner whose source has retired, and a deletion or privacy/visibility commit; remove required recovery evidence in separate cases | Detect missing state or inability to establish the completeness boundary even if every surviving row has valid references. No orphan stream is ignored, no ordinal/owner is reallocated, no stale journal or generation view is served, no new acknowledgement against uncertain registration, and no billing, watermark progress or payload retirement in uncertain scope. Keep affected reads including cached results and writes frozen; widen scope if it cannot be proved. A forced loss of evidence must not pass as a successful no-loss recovery. |
| OpenRouter down | The stub returns the routing 503 | Lines still land in `logs`. Clusters stay provisional with generic field names. No request goes to a host other than `us.openrouter.ai`. |
| Native crash in a job | A file that crashes a tree-sitter grammar | One job attempt fails. The `worker` process survives (T3.4.2). |
| Full disk | Fill a ClickHouse data disk on staging | Inserts fail, the loader backs off, and after qualified recovery exact eligible accepted membership and ledger reconcile; unresolved state stays frozen (T11.5). |

## Two demo apps carry the end-to-end tests, the demos and the docs

Both live in `bind-oss/examples/` under Apache-2.0 (T1.9.1).

- **`shop-node`.** A TypeScript API for signup, browsing, checkout and payment. It logs through every Node capture route of section 6, through a project-owned wrapper module, through a third-party library, and from caught exceptions. A second entry point exports the same logs over OTLP.
- **`shop-swift`.** One package with an iOS app target and a Linux server target. The app logs through `Bind.log`, through `os.Logger`, and through a wrapper that declares `#fileID` and `#line` default parameters. The server logs through swift-log on Vapor.
- **Scripted traffic.** A seeded driver runs virtual users through the funnel at fixed rates. It injects an error burst and a latency regression, and it ships two releases. The second release rewords one log statement and changes one field from cents to dollars. Those two edits exercise template lineage, drift and parser versions.
- **Known answers.** The driver writes a manifest of expected aggregates, such as orders per day, revenue, funnel conversion and error count. It computes them from its own event list, not from Bind. The manifest is the gold data for the chat eval, the dashboard must-have lists and the browser checks.
- **Docs.** CI extracts the quickstart snippets from the demo apps and compiles them.

## Browser checks walk the journeys a developer takes

Playwright 1.65.1 (research: solid2-frontend.md) drives the production build against the `make dev` stack with scripted traffic and the `llm` stub. The nightly run uses the live model.

| Journey | Asserts |
| --- | --- |
| Onboarding | Sign in by magic link, create a project, connect the stubbed repo, send a log, and see the first agent-built page in under 15 minutes (T11.9). |
| Logs | Search returns the seeded line. Live tail shows new lines over WebSocket. |
| Review queue | Rename a field on a provisional spec. A dashboard item on that field still renders. |
| Dashboard | The inspect drawer shows the query, the compiled SQL and ten rows. Pin, edit, and revert a changelog entry. |
| Chat | A question streams an answer whose numbers equal the driver manifest. Saving adds the item to a page. |
| Alerts and drift | Create a rule, test-fire it, see the incident. A changed log statement appears in the drift inbox. |
| Roles | A viewer cannot edit. A rotated ingest key stops working. |

A visual snapshot covers each display primitive in its five states and in both themes (T5.3.2). A test that passes only on retry is recorded as flaky with an owner, and it is fixed or deleted.

## Each launch stage exits on measured numbers

Section 18 names the stages and section 19 holds the checklists. The table below gives the measurements. F marks a founder-only step and W a step bound by wall-clock time.

| Measurement | To admit the first design partner | To leave design partners | To leave private beta |
| --- | --- | --- | --- |
| Parser accuracy | Benchmark baselines recorded and at target for grouping, extraction and field semantics | Extraction 0.995 by the live check on every partner project. Partners edit or reject at most 20% of agent specs. | Floors held on the benchmark and on beta projects |
| Lines handled without a model | Above 0.999 on the benchmark replay after warm-up | Above 0.999 on every partner project for 14 consecutive days (W) | Above 0.999 across beta projects. Time to first parser P95 under 10 minutes, the objective of section 15. |
| Keep rate of agent-built items | Not measured yet | At least 0.60 at 14 days, reported with count and interval (W) | At least 0.70 on at least 300 items (W) |
| Agent evals | Structuring floors met. Models recorded in `docs/gates/models.md`. | Dashboard and chat floors met on the demo fixtures | All floors met for 14 nightly runs in a row (W) |
| Conformance | Mesh, TypeScript and SQL agree | The same | All four runtimes agree, with Swift included |
| Isolation and redaction | The attack suite and the canary scan pass | No failure during the stage | No failure during the stage. Penetration findings above low severity are closed (F, W). |
| Load and failure | Mesh gates passed. Crashed-loader and poisoned-segment tests pass. | The canary stays green | Every row of the load and failure tables passes on the launch footprint. The 24-hour soak and the two-week beta run show no lost record (W). |
| Swift on devices | Simulator suite passes | The physical-device check passes (F) | An app that contains the SDK has passed App Store review (F, W) |

## Two Mesh gates in the first two weeks decide the data path

Two gates decide whether Mesh carries the data path (A6). Section 21 lists eight more P0 gates, for R2, ClickHouse inserts, compression, jobs, storage, backup, Postgres and WebSocket.

| Gate | Setup | Pass | If it fails |
| --- | --- | --- | --- |
| `gateway` on the Mesh HTTP server (T0.3.1) | A Mesh handler with TLS accepts 64 KiB gzip JSON posts and decodes them, at 2,000 requests per second for 10 minutes. A second run holds each request until a 500 ms group timer fires, as the grouped R2 write will. | P99 under 250 ms before the R2 write (section 18), with no 503. The second run reports the highest rate at which no request is refused. | Land keep-alive (M3) and non-blocking socket I/O (M4) in `vendor/mesh`, then measure again. Between 500 and 2,000 requests per second per node, add nodes, since `gateway` holds no state. Below 500, a starting floor, the HTTP server gets more runtime work in Mesh. D21 rules out a Rust `gateway` or a proxy. |
| `loader` match and extract (T0.3.2) | A pure-Mesh tokenizer, prefix tree and extractor over 1 million generated lines and 500 templates, on one core, with no `Regex` call | 50,000 lines per second per core, median of 5 runs, with extracted values checked against the generator's manifest | Profile the loader, fix the Mesh compiler and runtime where the time goes (M26), and measure again (T0.3.3). The loader stays in pure Mesh. |

The published Mesh evidence stops at 1,500 requests per second with one connection per request, and no string or regex benchmark exists (research: mesh-lang.md). Both gates therefore measure something no one has measured. The second `gateway` run matters most. A request waits 250 ms on average for its group timer, so 2,000 requests per second keeps about 500 requests open before any R2 time is added. That count sits at the 512-connection admission queue, and section 6 has `gateway` cap concurrent requests per node below it. The run shows whether the queue limit applies to requests that a handler already holds. If it does, one node carries fewer than 2,000 requests per second with grouped acknowledgement, and the measured rate sets the node count.

## Build order for the evaluation track

The Evaluation track owns `evals/` and the CI gates (section 18). Sizes use section 21's task scale. "New" marks work that section 21 does not list yet.

| Asset | Size | Depends on | Task |
| --- | --- | --- | --- |
| Golden vectors, runners, comparer and fuzzer | L | The spec JSON Schema | T2.1.2 to T2.1.6, T9.8 |
| Benchmark generator and grouping scorer | L | The `CallSite` JSON format. Not the indexer. | T2.6.3 |
| Brain implementation and the miner comparison report | M | The generator and the Drain miner | New |
| Captured-lines runner and the two-commit lineage set | M | The generator | New |
| Call-site resolution eval, with the in-place runner for copyleft repos | L | The indexer (P3) | T3.7.2 |
| Labeling tool and the gold set | L | The indexer, and founder time for disagreements | T4.4.1 |
| Structuring eval, model selection and its regression gate | L | The `llm` module and the gold set | T4.4.2, T4.4.3 |
| Dashboard eval, judge calibration and keep-rate counters | M | The demo fixtures and P6 | T6.9 |
| Chat question set | M | The driver manifest and P7 | T7.6 |
| Isolation case generator and SQL attack corpus | M | The `query` module (P5) | T1.8.4, T5.2.1, and new work |
| Nightly redaction canary scan | S | The demo traffic and the `llm` stub | New |
| Load suite and failure suite | L | The launch footprint (T11.1) | T11.4, T11.5 |

## What only the founder or the clock can do

| Step | Kind | Needed for |
| --- | --- | --- |
| Settle gold-set disagreements and score 30 dashboards to calibrate the judge | Founder | T4.4.1, T6.9 |
| Read the n8n and Directus license terms, and review licenses before any benchmark result is published | Founder | The benchmark corpus |
| Run the physical-device check and submit an app with the SDK for App Store review | Founder, wall-clock | Private beta exit |
| The 14-day keep rate, the 24-hour soak, the two-week beta run, 14 nightly runs in a row | Wall-clock | Stage exits |
| Book the penetration test | Founder, wall-clock | Private beta exit |
