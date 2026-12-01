# 4. Code analysis scope and roadmap

This section defines what the service learns from a customer's source code and how it learns it without building or running that code. It covers the call-site index, how a log record finds its logging statement, the launch languages, the languages after launch, and the numbers the analysis must reach.

## A record carries one of three levels of evidence

The capture route decides how much the service knows about a record before any analysis runs. Each tier leaves a different amount of static work.

| Tier | Evidence on the `RawRecord` | Capture routes (section 6) | Static work left |
| --- | --- | --- | --- |
| 1 | `tpl` and `callsite` | `@bind/node` tagged template and named event, `Bind.log` with the SDK interpolation type, the `#log` macro | None for matching. The index supplies the source text of each hole, which names the fields. |
| 2 | `callsite` only | OpenTelemetry `code.file.path` and `code.line.number`, the swift-log handler, sampled `console.*` stack capture | Look up the call site at that file and line, then check its skeleton against the body. |
| 3 | Neither | pino and winston transports, OTLP without `code.*`, any plain text | Align the mined template against every skeleton of the service. |

Three consequences follow.

- A record with `tpl` and no `callsite` matches like tier 1. The `OSLogStore` poller and Node without source maps produce such records. The worker finds the call site by an exact lookup on `skeleton_hash`.
- Tier 2 is rare in the launch languages. No JavaScript OpenTelemetry log bridge fills `code.*`, and the Python, Go and Java bridges fill it only when configured (research: platform-facts.md).
- Tier 3 is the main case for a customer who keeps pino, winston or `os.Logger` calls unchanged. Alignment quality decides field-name quality there.

## The analysis reads code and never runs it

The worker never installs dependencies, never builds, and never executes anything from a customer repo. It runs no `npm install`, no `tsc`, no `swift build`, no package script, no macro expansion and no git hook. It parses `Package.swift` and `package.json` as text.

That rule has three costs, and the design accepts each one.

- **No compiler types.** IndexStoreDB needs a compile of every file, and SourceKit-LSP background indexing supports only SwiftPM projects (research: swift.md). The indexer takes type hints from annotations, literal initializers, format specifiers, a small table of known return types, and names. The structuring agent's model reads the code for the rest. Observed sample values settle any disagreement (section 10).
- **No dependency source.** `node_modules` and resolved Swift packages are not in the repo, so a line that a library emits has no call site.
- **Approximate name resolution.** A callee resolves by declaration, import and name, not by type. The indexer records how it recognized each logging call, so later steps can weigh that.

## The call-site index holds every logging call per repo and commit

### `CallSite` fields

| Field | Type | Meaning |
| --- | --- | --- |
| `site_id` | UInt64 | Hash of `repo_id`, `path`, `symbol`, `skeleton_hash` and the ordinal among equal skeletons in that symbol. Stable across commits while the statement text and its function stay the same. The loader writes it to `logs.callsite_id`. |
| `repo_id`, `commit_sha` | ID, 40 hex characters | The commit at which the worker resolved this row. |
| `service` | String or null | From the service mapping at the end of this section. |
| `path` | String | Repo-relative file path. |
| `line`, `end_line`, `column` | Int | Span of the call expression, 1-based. |
| `symbol` | String | Enclosing function or method, such as `CheckoutService.complete`. Feeds `source.symbol` in the spec. |
| `language` | `ts`, `tsx`, `js`, `jsx`, `swift` | |
| `logger` | String | The base sink, such as `pino.info` or `os.Logger.error`. Feeds `source.logger`. |
| `sink_chain` | List of symbol references | The wrappers between this call and the base sink. Empty for a direct call. |
| `recognized_by` | `bound`, `named`, `wrapper`, `declared`, `configured` | How the indexer decided that this call logs. |
| `level` | 0 to 24, or null | Severity from the method name or a level argument. |
| `kind` | `text`, `object`, `args` | The match kind that the skeleton supports (section 5). |
| `skeleton` | List of `{lit}` and `{hole: n}` | The message after wrapper frames are applied. Same segment shape as `match.segments`. |
| `holes` | List | One entry per hole: `n`, `expr` (source text), `name_hint`, `type_hint`, `class_hint`, `origin` (`interpolation`, `format_arg`, `concat`, `inlined`, `opaque`), and `privacy` for `os.Logger`. |
| `payload_keys` | List | For object logging: `key`, `expr`, `type_hint`. |
| `skeleton_hash` | UInt64 | Hash of the literal parts, computed with the function the loader applies to `tpl.strings`. |
| `completeness` | `full`, `partial`, `opaque` | `opaque` means the whole message is one hole. |
| `flags` | Set | `test_path`, `generated`, `variant_of:<site_id>`. |
| `extractor_version` | Int | Rises when extraction rules change. |

### Postgres stores rows per file content, not per commit

A repo with 5,000 logging calls and 2,000 indexed commits would hold 10 million rows if each commit stored its own copy. Postgres stores the resolved rows of each file once, keyed by `(repo_id, path, blob_sha, resolve_hash)`. `resolve_hash` covers the cross-file inputs that the rows used: the sink set and the values of imported constants. A commit is a manifest, one compressed list of file-index IDs. A push that changes three files adds rows for three files and one manifest.

The indexed commits are the default-branch head, every commit that a `release` maps to, and the heads of open pull requests for drift analysis (section 11).

### Parsing runs in a job attempt, so a parser crash costs one retry

Mesh runs each durable job attempt in a fresh OS process, and a fault in native code kills the process it runs in (research: mesh-lang.md). Tree-sitter is C code inside Mesh's tree-sitter module (M23), so every parse happens inside a job attempt and never in a long-lived `worker` actor. Indexing uses three job types.

1. `index.extract` parses a chunk of files. The native call takes a language tag and the file bytes and returns serialized `FileFacts`, because only scalars and byte buffers cross the Mesh native boundary (research: mesh-lang.md). `FileFacts` lists declarations with their parameters and default values, imports and exports, string constants, and every call that has a string-like argument. The job stores facts keyed by `(blob_sha, extractor_version)`, so no file content is parsed twice.
2. `index.sinks` computes the sink set of a commit from declaration facts alone.
3. `index.resolve` builds `CallSite` rows for a chunk of files and writes the manifest. It is pure Mesh.

These limits apply. Each number is a starting value.

- A chunk is 200 files or 20 MiB of source, sized to finish inside the 60-second default handler timeout (research: mesh-lang.md).
- Before each native call, the attempt records the blob that it is about to parse. A later attempt that finds that marker with no result skips the blob, and marks it `poison` after the second crash.
- The package must stop a parse that runs longer than 2 seconds. The attempt timeout is the backstop.
- The indexer skips a file over 512 KiB, a file with a line over 2,000 characters, and the directories `node_modules`, `dist`, `build`, `.build`, `Pods`, `Carthage` and `vendor`.
- Every job is safe to repeat. Each one writes rows keyed by content hashes and updates nothing in place.

## How the indexer finds logging calls

### Known logger APIs seed the sink set

A sink is a function whose argument becomes a log message. The seed sinks are a data table per language, versioned with `extractor_version`. Each entry names the module, the callee, the message argument, the format style, the level and the payload argument.

| Language | Sink | Message format | Payload |
| --- | --- | --- | --- |
| TypeScript, JavaScript | `console.log`, `info`, `warn`, `error`, `debug`, `trace` | All arguments, under `util.format` rules | None |
| TypeScript, JavaScript | pino `logger.<level>([mergingObject], [message], [...interpolationValues])` | The message string, with placeholders `%s`, `%d`, `%o`, `%O`, `%j` | Keys of the merging object and of `child(bindings)` |
| TypeScript, JavaScript | winston `logger.<level>(message, meta)`, `logger.log(level, message, ...)`, `logger.log({ level, message })` | The message string. `util.format` placeholders apply only when the app enables `format.splat()` | Keys of the meta object |
| TypeScript, JavaScript | `@bind/node` `log.<level>` | Tagged template, or event name plus object | Object keys |
| Swift | `os.Logger` methods | `OSLogMessage` interpolation | Privacy label per hole |
| Swift | `os_log`, `NSLog` | printf format string | None |
| Swift | swift-log `Logger` methods | Interpolation | Keys of a `metadata:` dictionary literal |
| Swift | CocoaLumberjack `DDLog*` | Interpolation | None |
| Swift | `Bind.log`, `#log` | Interpolation | None |

The pino and winston rows come from each project's own API documentation (`https://github.com/pinojs/pino/blob/main/docs/api.md`, `https://github.com/winstonjs/winston#readme`). The Swift rows come from the sampled apps (research: swift.md). XCGLogger and SwiftyBeaver get entries when their evaluation repos, Home Assistant and Firefox, are indexed.

With no types, the indexer decides in one of two ways that `x.info(...)` is a logging call. A `bound` receiver traces through local assignments, constructor parameters, imports and re-exports to a seed constructor such as `pino()` or `winston.createLogger()`. A `named` receiver matches a name pattern (`log`, `logger`, `*Logger`, `*Log`), the method is a level name, and the first or second argument is string-like. A `named` call ranks below a `bound` call in alignment tie-breaks.

### Wrapper discovery is a fixpoint over an approximate call graph

Six of ten sampled Swift apps log through a project-owned wrapper (research: swift.md). Strapi, n8n and Backstage wrap their logger in an internal package (research: prior-art-and-benchmarks.md). A function that forwards a message parameter to a sink is itself a sink.

1. Start with the seed sinks.
2. For each function outside the set, look for a call to a sink whose message argument is one of the function's own parameters, alone or inside a string that adds literals.
3. Add that function to the set. Record its message parameter, its level (fixed, or a parameter), its payload parameter, and its frame. The frame is the skeleton that the wrapper passes on, with one hole that stands for the caller's message. `"[\(category)] \(message)"` gives a frame of a literal bracket, a hole, a literal, and the message.
4. Repeat until the set stops growing, or after 5 rounds.

The call graph is approximate. A callee resolves in this order: a declaration in the same file, an ES module or CommonJS import followed through re-exports, a workspace package name mapped to its directory, a `tsconfig.json` `paths` alias, and for Swift a type name plus method name plus argument labels inside the module. When several declarations share a name, the call counts as a sink call only if every candidate is a sink.

The skeleton of a call site is its own message argument, substituted into each frame along `sink_chain`.

**The Swift default-parameter signal.** A Swift function is a sink with `recognized_by: declared` when it declares a `#file`, `#fileID`, `#filePath` or `#line` default parameter and takes a `String`, an `@autoclosure () -> String` or an `Any` message. The rule holds even when the body never reaches a seed sink. Signal's `Logger.info`, Element X's `MXLog.info` and Firefox's `logger.log` all have this form (research: swift.md).

A project can add sink entries in its repo settings for a wrapper that discovery misses. Those calls carry `recognized_by: configured`.

## Each construct has one reconstruction rule

A skeleton is the message as literal segments and holes. The indexer builds it from the syntax tree of the message argument.

### TypeScript and JavaScript

| Construct | Example | Result |
| --- | --- | --- |
| Template literal | `` `order ${order.id} paid` `` | Literal parts, and one hole per `${}` with its expression text. |
| String concatenation | `"order " + id + " paid"` | The `+` chain, flattened left to right. A string literal becomes a literal. Every other operand becomes a hole. |
| `console.*` with several arguments | `console.log("order", id, "paid")` | The arguments joined by single spaces, as `util.format` does when the first argument has no specifier. A non-string argument is a hole. |
| `util.format` placeholders | `console.log("took %d ms", ms)` | `%s`, `%d`, `%i`, `%f`, `%j`, `%o` and `%O` each bind the next argument as a hole. `%%` is a literal percent sign. Extra arguments append as space-separated holes. `%d`, `%i` and `%f` set a numeric type hint. `%j` sets class `json`. |
| pino message plus object | `logger.info({ orderId, cents }, "order paid")` | `kind: object`. The message string becomes the `message` sub-pattern. The object keys become `payload_keys` with their value expressions. |
| winston message plus object | `logger.info("order paid", { orderId })` | Same as pino, with the meta object as the payload. |
| Constant | `logger.info(MSG)`, `logger.info(Messages.ORDER_PAID)` | The identifier resolves to a `const` binding, or to a member of a `const` object, that has a literal initializer. The indexer follows up to 3 import hops. |
| Small helper | `logger.info(describe(order))` | One level of inlining. The helper must be a single-return function or an expression-bodied arrow that returns a string-building expression. The argument's source text replaces each parameter. |
| Conditional | `ok ? "saved" : "failed"` | One call-site row per branch, up to 4 variants, each flagged `variant_of`. |

The `util.format` rules are from the Node.js documentation (`https://nodejs.org/api/util.html`).

### Swift

| Construct | Example | Result |
| --- | --- | --- |
| String interpolation | `logger.info("order \(order.id) paid \(cents)")` | Text nodes become literals. Each `interpolated_expression` node becomes a hole (research: swift.md). Multi-line and raw string literals follow the same rule. |
| `os.Logger` privacy label | `"\(email, privacy: .private)"` | The hole keeps its `privacy` label. `os.Logger` redacts an interpolated string by default (research: swift.md), so an unlabeled string hole is marked as one that can arrive masked. |
| `String(format:)` | `String(format: "took %.2f ms for %@", ms, name)` | printf specifiers bind the arguments in order. `%d` and `%u` hint an integer. `%f`, `%e` and `%g` hint a float. `%@` and `%s` hint a string. `%x` hints class `hex`. `%%` is a literal. |
| `os_log` and `NSLog` | `os_log("order %{public}@ paid %d", id, cents)` | The same printf rules. A `{public}` or `{private}` annotation becomes `privacy`. |
| swift-log | `logger.info("order \(id) paid", metadata: ["order_id": "\(id)"])` | The interpolation gives the text skeleton. The keys of a dictionary literal become `payload_keys`. |
| Wrapper | `MXLog.info("sync took \(ms) ms")` | The argument skeleton, placed into the wrapper's frame. |
| Constant | `Logger.info(Strings.started)` | A `let` or `static let` with a literal initializer, or an enum case with a `String` raw value. |

The specifier list is Apple's (`https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/Strings/Articles/formatSpecifiers.html`).

### What stays a hole

The indexer stops at anything that it cannot read as text. Each item below becomes one hole with `origin: opaque`, and the structuring agent types that hole from samples.

- A call result that is not an inlined helper, such as `JSON.stringify(x)`, `items.join(", ")` or `String(describing: value)`.
- An error rendering, such as `err.message`, `"\(error)"` or `error.localizedDescription`.
- A variable assigned more than once, a parameter of a function that is not a wrapper, and a string built in a loop.
- A run-time lookup, such as a localization key or remote configuration.
- An object printed by `util.inspect` or by Swift's default description. That hole takes class `until` or `rest`.

A call whose whole message is one opaque hole gets `completeness: opaque` and produces no template. Its row stays in the index, because a tier 2 record that names it still gets its code context.

## Alignment compares tokens, then checks samples

Alignment answers one question. Which call site emitted this template? The worker runs it for every mined template, and for an SDK template whose `skeleton_hash` lookup missed.

**Candidates.** The candidates are the skeletons of the record's service at the commit of the record's `release`, or at the default-branch head when the release is unknown. An inverted index from literal tokens to call sites returns the 50 candidates that share the template's rarest tokens. Tier 2 evidence replaces that search with the call sites whose span contains the reported line, then any call site in the same function.

**Tokens.** Both sides use the loader's tokenizer (section 6). A skeleton hole and a template wildcard are both wildcards.

**Score.** The score is a weighted longest common subsequence over tokens, which costs O(n·m) per candidate.

```
w(t)      = ln(1 + N / df(t))
recall    = weight of skeleton literals matched in order / weight of all skeleton literals
precision = weight of template literals explained        / weight of all template literals
score     = 2 * precision * recall / (precision + recall)
```

`N` is the number of call sites in the service, and `df(t)` is the number of call sites whose skeleton contains token `t`. "failed" therefore weighs less than "refund". Three rules apply during matching.

- A skeleton hole absorbs 0 to 8 template tokens.
- A template wildcard may cover a skeleton literal that its class accepts, at half weight. The miner masks numbers that are literal in the code.
- Up to 6 leading template tokens are left out when the skeleton does not explain them. Log formatters add a time, a level and a logger name.

**Sample check.** The worker compiles the best skeleton to segments and runs the text matcher over the stored samples. The token score ranks the candidates. The sample check decides.

| Outcome | Condition | Next step |
| --- | --- | --- |
| Resolved | Score of at least 0.80, sample match of at least 95%, and a margin of 0.10 over the runner-up or a runner-up with the same skeleton | The call site becomes the spec's `source`. |
| Ambiguous | Score from 0.50 to 0.80, or a margin under 0.10 | The top 3 candidates go to the escalation loop (section 10). |
| Unresolved | Score under 0.50, or sample match under 95% | Sample-based inference. |

The 0.80 threshold follows the similarity threshold that LILAC uses to merge templates in its cache (research: prior-art-and-benchmarks.md). All four numbers are starting values, tuned on the benchmark in section 17.

Ties break in this order.

1. A call site that any record in the cluster names.
2. A call site in the record's `service`.
3. A call site present at the release's commit, over one present only at the head.
4. A call whose `level` equals the records' `severity`.
5. The higher sample match rate.
6. More literal tokens, the rule the prefix tree also uses (section 6).
7. Hole type hints that fit the observed values.
8. `bound` over `named`, and a non-test path over a test path.

Candidates that are still tied share the template. The spec's `source` names the first by path, and the spec enters review as `ambiguous_site`. Identical skeletons at several call sites produce one `Template`, because the matcher cannot tell their text apart. Records that carry a call site keep the distinction in `logs.callsite_id`.

### Reported paths match by suffix

A record's `callsite.file` is not a repo path. Swift's `#fileID` is `<module>/<file>`, `#filePath` and Swift 5's `#file` are absolute build paths, and the sampled apps use all three (research: swift.md). Node reports a run-time path, or a source path when source maps are deployed (section 6).

- The registry snapshot keys each call site by the shortest path suffix that is unique at that commit.
- For `#fileID`, the module name maps to a SwiftPM target directory. Two files in one module cannot share a name (research: swift.md).
- A reported line inside a wrapper function means that the wrapper did not forward its location. The candidates are then the callers of that wrapper.

## Some logs have no call site, and samples are the fallback

| Kind | Example | Why it does not resolve |
| --- | --- | --- |
| Third-party library output | An ORM's query log, a framework's request log | The library's source is not in the repo, and the analysis installs nothing. |
| Message built from an exception | `logger.error(err.message)`, `"\(error)"` | The call site is known, but its skeleton is one opaque hole. The text comes from wherever the error was created. |
| Fully dynamic string | A message assembled in a loop, or read from a localization table | No literal survives to align on. |
| Platform output | Runtime warnings, stack trace lines | No first-party statement exists. |
| No index | An unsupported language, or a repo that is not connected | |

The fallback is sample-based inference. The miner's template supplies the pattern, the samples supply the hole classes, and the structuring agent names the fields from the samples alone. Section 10 caps the confidence of such a spec below the `active` threshold, so it applies as `provisional`. LLM-SrcLog sends the same two cases, exception messages and third-party lines, to a Drain fallback and reports lower precision there (research: prior-art-and-benchmarks.md).

## Indexing starts at repo connect and follows each push

| Trigger | Work | Result |
| --- | --- | --- |
| Repo connect | Fetch the tarball at the default-branch head (section 11). Extract every source file. Compute sinks. Resolve. | Each `full` or `partial` skeleton becomes a `Template` with `source.kind: callsite`, status `dormant`, and no spec. The loader's prefix tree holds it before the first log arrives. |
| Push to the default branch | Extract only blobs not seen before. Recompute the sink set. Resolve the changed files and the files that import a changed constant. If the sink set changed, also resolve the files that call an added or removed sink. | New skeletons become templates. The template of a removed call site stays while old releases run, and retires after 30 days without a record. |
| First record of a `release` whose commit has no manifest | Index that commit by its changed files against the nearest indexed commit. | The call-site key lookup works for that release. |
| Pull request opened or updated | Index the head commit (section 11). | Input for drift analysis. Nothing reaches the registry until the commit lands. |
| `extractor_version` rises | Extract every connected repo again at low priority. | Rows under the new version replace the old manifest. |

Two reverse indexes in Postgres make the push case cheap: files by imported symbol, and files by callee name. A `dormant` template costs no model call. Section 10 describes when a model first sees it.

## Swift parsing starts with tree-sitter and has a measured fallback

The Swift grammar package that Bind adds to `mesh-lang` (M23) uses `alex-pinkus/tree-sitter-swift`, which is MIT-licensed, at release 0.7.3. The grammar exposes interpolations as `interpolated_expression` nodes and reports a 100% parse rate on its own corpus. The repo does not check in `parser.c`, so the package build generates it with the tree-sitter CLI and vendors the output at a pinned version. Open issues report misparses around `#if` inside `switch`, macros with generic arguments, and a call that looks like a subscript, and one issue reports a different tree on macOS and Linux (research: swift.md). The conformance tests for the package therefore run on Linux x86_64 and arm64, the deploy targets.

The evaluation harness measures two rates on the eight Swift evaluation repos (research: swift.md).

- **File failure rate.** The share of files whose tree contains an `ERROR` or `MISSING` node.
- **Call-site loss.** The share of logging calls that a reference extractor finds and tree-sitter does not. The reference is a SwiftSyntax script that runs in the harness on open-source repos only.

If call-site loss exceeds 2%, the fallback is SwiftSyntax. SwiftSyntax is a pure parser, needs no project build, and supports Linux (research: swift.md). Mesh has no subprocess API (research: mesh-lang.md), so the fallback first adds one to Mesh (M11). `index.extract` then runs a small SwiftSyntax command-line tool on the file bytes and reads the same `FileFacts` from its output. The tool runs with no network egress and sees only the bytes it is given. The first step is hybrid: only a file with an `ERROR` node inside a function that contains a logging call goes to SwiftSyntax.

## Monorepos map each service to path globs

A record names its `service`. The index needs the files that belong to that service, so that alignment searches a few hundred skeletons and not the whole repo.

- **Stored form.** One row per service: the service name, include globs and exclude globs. The developer edits the mapping in the web app (section 13). Section 11 covers the optional `bind.yaml`.
- **Detection for JavaScript.** `workspaces` in `package.json`, `pnpm-workspace.yaml`, and each workspace package's `name`. A sibling package listed in `dependencies` joins the service's globs, so a shared logger package is in scope.
- **Detection for Swift.** Each target in `Package.swift`, read from the literal arguments of `.target` and `.executableTarget` with tree-sitter. The manifest is never evaluated. Each `.xcodeproj` directory proposes one service.
- **Applying a proposal.** A detected package whose name equals an observed `service` value applies at once. Any other proposal waits for the developer during onboarding.
- **No mapping.** The candidate set is the whole repo, and tie-break 2 does not apply.

## Python, Go, then Kotlin and Java follow the launch languages

A language is a grammar, a sink table and a set of construct rules that emit `FileFacts`. The fixpoint, the resolver and the aligner are shared. Each later language is therefore size M, against L for each launch language.

| Stage | Language | Loggers covered | What it needs | Existing work that helps |
| --- | --- | --- | --- | --- |
| Launch | TypeScript, JavaScript, TSX, JSX | `console`, pino, winston, `@bind/node`, project wrappers | The `typescript` and `tsx` grammars of tree-sitter-typescript (`https://github.com/tree-sitter/tree-sitter-typescript`), and tree-sitter-javascript | No open-source extractor of JavaScript log call sites was found, so this is new code. Backstage, Payload and Strapi are the evaluation repos (research: prior-art-and-benchmarks.md). |
| Launch | Swift | `os.Logger`, `os_log`, `NSLog`, swift-log, CocoaLumberjack, `Bind`, project wrappers | tree-sitter-swift | The eight evaluation repos (research: swift.md). |
| After launch, first | Python | stdlib `logging`, structlog, loguru | tree-sitter-python, `%`-style and f-string rules, a Python SDK | log2src maps log lines to Python source with tree-sitter and is MIT-licensed. The OpenTelemetry Python handlers can fill `code.*`, and the SDK's own handler does so by default, so tier 2 is common. Home Assistant, Airflow and Prefect are evaluation repos (research: prior-art-and-benchmarks.md, platform-facts.md). |
| Second | Go | `log/slog` first. The rest of the list is set from a survey of evaluation repos when the stage starts. | tree-sitter-go, key-value argument rules | The `otelslog` bridge fills `code.*` with `WithSource(true)` (research: platform-facts.md). |
| Third | Kotlin and Java | Logback and Log4j2 first | tree-sitter-java, tree-sitter-kotlin, `{}` placeholder rules | The Logback and Log4j2 appenders fill `code.*` with `captureCodeAttributes`. LLM-SrcLog shows the method on Java but has no license, so only its ideas are usable. 26.7% of Java projects, and 92% of very large ones, have their own logging utility, so the wrapper fixpoint applies there too (research: platform-facts.md, prior-art-and-benchmarks.md). |

Python comes first because decision D1 already names it and because its OpenTelemetry bridge supplies call sites. Kotlin and Java ship together because they share logger libraries.

## Targets are set per tier and per language

No published work measures call-site resolution for TypeScript or Swift (research: prior-art-and-benchmarks.md). The targets below are hypotheses that the benchmark in section 17 tests before the design-partner stage. The one outside reference is an industrial Java study that reports 97.6% accuracy for static matching, a figure the research marks as unverified.

| Metric | Definition | TypeScript and JavaScript | Swift |
| --- | --- | --- | --- |
| Index recall | Logging calls found, over logging calls in a hand-labeled sample of 200 per evaluation repo | 95% | 90% |
| Skeleton completeness | Found calls with `full` or `partial`, over found calls | 85% | 85% |
| Resolution, tier 1 | Templates with a resolved call site, over templates seen | 99% | 99% |
| Resolution, tier 2 | Same | 95% | 95% |
| Resolution, tier 3 | Same, counted over first-party templates only | 80% of templates, 90% of records | 75% of templates, 85% of records |
| Wrong-site rate | Templates aligned to a call site that did not emit them, over resolved templates | Under 1% | Under 1% |
| File failure rate | Files with an `ERROR` or `MISSING` node | Under 0.5% | Under 2% |

- **Offline measurement.** The benchmark fills each skeleton from the evaluation repos with synthetic values, strips the source information to simulate each tier, and checks that alignment returns the originating call site.
- **Live measurement.** `records_by_route` (section 6) joined with each template's `source.kind` gives resolution by records, per project and per language, on the internal admin console.
- **Priority.** The wrong-site rate matters most. An unresolved template gets a `provisional` spec with generic names. A wrong call site gets confident names that are false.

## Work units and their sizes

| Unit | Size | Depends on |
| --- | --- | --- |
| Tree-sitter in Mesh with four grammar packages (M23), and `FileFacts` output in Bind | L | The Mesh tree-sitter module on Linux x86_64 and arm64 |
| Seed sink tables and receiver rules for both languages | M | `FileFacts` |
| Sink fixpoint, frames and the Swift default-parameter signal | M | Sink tables |
| Skeleton reconstruction for TypeScript and JavaScript | L | `FileFacts` |
| Skeleton reconstruction for Swift | M | `FileFacts` |
| Index jobs, manifests and incremental indexing | L | Durable `Jobs`, repo fetch (section 11) |
| Aligner and path-suffix keys | M | The loader's tokenizer (section 6) |
| Service detection | S | Index jobs |
| Evaluation harness and the SwiftSyntax reference script | M | Benchmark (section 17) |
