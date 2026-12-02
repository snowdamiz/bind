# 21. Task breakdown and the first two weeks

This section turns the roadmap in section 18 into epics and tasks that an agent can pick up and finish. It ends with a checklist for the first two weeks.

Checked tasks have landed with evidence for their stated check. An open implementation or qualification pull request is not a completed task.

## How to run a task

1. Take one task. A task is one pull request unless it says otherwise.
2. Read the plan section named in the epic heading before you write code.
3. Stay inside the directories your track owns (section 18). A task marked **shared** adds to a schema directory or changes `RawRecord`. Each migration and each DDL change is its own new file with a timestamp in its name, so shared tasks run together. The coordinator orders two shared tasks only when both change the same table or both change `RawRecord`.
4. A task is done when its check ran against the real artifact and the pull request links the evidence: a test run, a log line, a screenshot, a report file. A passing compile is not a check.
5. If Mesh is the obstacle, fix Mesh. Bind dogfoods the language, so a broken part of Mesh is fixed as part of the task that found it. Follow the Mesh track rules in section 18, and write the reproduction first.
6. If the task adds pure decision logic in Mesh, add its law in the same pull request and keep its `meshc test` tests (section 17). The check runs both.

Sizes are S (a single small change), M (a feature with tests) and L (several linked changes, still one reviewable unit). Split anything larger.

### Which model builds a task

Each task names its model after its size, as in `(M, Sol)`. Section 18 gives the rule and the exact settings. In short:

| Tag | Model | Builds |
| --- | --- | --- |
| Opus | Claude Opus 5.5 at `xhigh` | Design and visual work, meaning anything a person sees or interacts with: the web app, the admin console, and the layout of public pages |
| Sol | GPT-6.2 Sol at `xhigh` | Everything else: the four services, the Mesh modules, Mesh migrations, fixes and additions to Mesh itself, SDKs, the CLI, infrastructure, ClickHouse DDL, evals, benchmarks, docs text, and the text of emails and Slack messages |

A task tagged with two models is two pull requests, split at the directory boundary. The first model named owns the task's check.

### Run eligible work within integration capacity

The coordinator starts tasks whose inputs exist within the integration capacity in section 18, each as its own subagent in its own worktree. Phases and epics do not gate unrelated work. A task marked "one task per kind", "per primitive" or "per tool" fans out within that capacity. Drain review, qualification and merge-ready changes first; merge under the standing authority in section 18. Task checks and completion criteria are unchanged.

## P0. Foundations and Mesh gates

### E0.1 Repos and toolchain (section 3)

- [x] **T0.1.1** (S, Sol) Create the `bind` repo (private when created; public since 2026-12-02, D10) and the public `bind-oss` repo with the directory layout from section 3. Check. CI runs a no-op job on both. [Bind](https://github.com/snowdamiz/bind/pull/1) · [Bind-OSS](https://github.com/snowdamiz/bind-oss/pull/1).
- [ ] **T0.1.2** (S, Sol) Add `mesh-lang` as the `vendor/mesh` submodule at the newest `main`, with `branch = main` in `.gitmodules`. Record the policy of D19 in `docs/mesh-pin.md`. Check. `git submodule status` prints the commit that upstream `main` pointed at when the task ran.
- [ ] **T0.1.3** (M, Sol) Build `meshc` from the submodule in CI with Rust and LLVM 21 for Linux x86_64, and cache the result (M1). Check. The `toolchain` job uploads `meshc` keyed by the commit that `vendor/mesh` records, and the uploaded `meshc --version` runs.
- [ ] **T0.1.4** (S, Sol) Publish a build image that holds the toolchain. Check. `docker run bind-build meshc --version` works on a clean machine.
- [ ] **T0.1.5** (S, Sol) Add a Mesh service with `GET /healthz` and one test. Check. CI starts it and `curl` returns 200.
- [ ] **T0.1.6** (S, Sol) Write `AGENTS.md`: track ownership, the shared-file rule, the Mesh fix procedure, the done rule above, the model for each kind of work, the bounded parallel execution and integration queue rules (section 18), the dogfooding rule that a broken part of Mesh gets fixed in Mesh, the rule that Bind builds on the newest Mesh `main` (D19), and the rule that pure Mesh logic gets laws and keeps its tests (D20). Check. The file exists and CI fails a pull request that edits two tracks' directories without the `shared` label.
- [ ] **T0.1.7** (S, Sol) Add CI gates: `meshc fmt` and `meshc lint`, secret scanning, `cargo audit` for `vendor/mesh`, and a license check. Check. A seeded secret fails the build.
- [ ] **T0.1.8** (S, Sol) The Mesh bump job (D19, M1). Every hour, CI compares `vendor/mesh` with upstream `main`. When `main` has moved, the job opens a pull request that moves the submodule, builds the toolchain and runs the full suite with the law checks. It merges the pull request when everything passes. A bump changes only the submodule commit, so it needs no model review. A failing bump opens a Mesh track task with the failing output. Check. A bump to a new upstream commit merges with no human step, and a bump to a commit that breaks a test stays open and opens the task.
- [ ] **T0.1.9** (S, Sol) Law checks in CI (D20, section 17). On every pull request, run `meshc verify . --json` in each Mesh package, and run `--preserve` against a baseline that the trusted compiler builds from the base branch outside the candidate's checkout. Nightly, run `--verdict --emit-proof` and replay the artifacts with `meshc replay --project`. Add the OTLP retry rule of section 6 to `lib/`, for the module that sends Bind's own logs (section 15), with its law and its `meshc test` regression test, as the first pair. Check. A pull request that deletes a law fails. So does one that changes a law without the `law-change` label. A seeded bug in the retry rule fails both `meshc verify` and `meshc test`.

### E0.2 Local environment (section 6)

- [ ] **T0.2.1** (M, Sol) `make dev` starts ClickHouse, Postgres, MinIO and four stub processes. Check. `make smoke` posts one record and reads it back from MinIO.
- [ ] **T0.2.2** (M, Sol, **shared**) Add the Postgres migration directory and a versioned ClickHouse DDL directory with one apply command. Every migration and every DDL change is its own file with a timestamp in its name, so tasks that run in parallel never edit the same file. Check. Running `make migrate` twice changes nothing the second time, and two branches that each add a migration merge with no conflict.

### E0.3 Mesh gates (sections 6 and 18)

Each gate writes a report to `docs/gates/<name>.md` with the command, the machine, the Mesh commit, the numbers and a pass or fail line.

- [ ] **T0.3.1** (M, Sol) Gateway gate. A Mesh handler serving TLS with `HTTP.serve_tls` accepts 64 KiB gzip JSON posts and decodes them. Drive it at 2,000 requests per second for 10 minutes. Run it a second time with each request held as section 6 groups them: until a 500 ms timer, 8 MB, or 350 held requests on the node. Check. The report shows P50, P99 and the 503 rate against the target in section 18, and the highest rate the second run sustains with no refusal.
- [ ] **T0.3.2** (M, Sol) Loader gate. A pure-Mesh tokenizer, prefix tree and extractor run over a generated corpus of 1 million lines and 500 templates. Check. The report shows lines per second per core against the 50,000 target.
- [ ] **T0.3.3** (M, Sol) Only if T0.3.2 fails. Profile the loader kernel, fix the Mesh compiler or runtime where the time goes (M26), and measure again. Check. The report shows both numbers side by side and links the Mesh pull requests.
- [ ] **T0.3.4** (M, Sol) R2 gate. Sign requests with SigV4 in Mesh. Write and read 1,000 objects of 8 MB in a `us` jurisdiction bucket. From a second process, list a prefix with `start-after` while the first writes to it. Check. Zero errors, the report shows P50 and P99 for both operations, and every object appears in a listing as soon as its PUT has returned.
- [ ] **T0.3.5** (S, Sol) ClickHouse insert gate. Insert blocks of 100,000 rows over HTTP from Mesh with a deduplication token, then replay the same blocks. Check. The row count does not change on replay.
- [ ] **T0.3.6** (M, Sol) Compression gate. Add gzip and zstd to Mesh with streaming decode and a size limit (M21), and call them from a Bind test. Check. A round trip passes in CI on Linux x86_64, and a decompression bomb is refused.
- [ ] **T0.3.7** (M, Sol) Jobs soak (M13, D22). Run 100,000 durable jobs with injected failures and killed workers. Each job increments a counter idempotently. Exercise every `Jobs` feature Bind uses: `Jobs.enqueue_in` with a rolled-back transaction, `unique` and `request_key` conflicts, `timeout_ms` of 150 seconds, `retry_after` and `snooze`, a cron schedule, `listen: true` wake-ups, both execution modes, and `Jobs.read_events`. Check. Every counter equals 1, no job is stuck, a rolled-back enqueue leaves no job, and each feature has a passing test. Each defect found is a Mesh fix (section 18).
- [ ] **T0.3.8** (L, Sol) Storage spike. Apply the `logs` and `events` DDL from section 6 on the pinned ClickHouse version and load 100 GB of synthetic data. Check. The report gives the compression ratio, confirms the column-based TTL and the `text` index work, and compares a slot-column query with the same query on a map column. It also proves the tenant mechanism of section 9: a row policy on a custom setting, sent with `readonly=1`, returns one project's rows and refuses a statement that tries to change the setting. The final DDL is committed.
- [ ] **T0.3.9** (M, Sol) Backup gate. Run `BACKUP ... TO S3` against R2 and restore into an empty node. Check. Row counts match. If the gate fails, repeat it against OVHcloud object storage and record the outcome.
- [ ] **T0.3.12** (M, Sol) Cold volume gate. Put the `events` table's `cold` volume on an R2 disk in the `us` jurisdiction. Move 60-day-old parts, merge them, read them through the cache, run a lightweight delete and then `APPLY DELETED MASK` on a table that mixes many projects, and restore from a backup. Count the R2 requests each step makes. Check. Every step succeeds, and the report gives the latency of a 13-month field query, the latency of a dashboard page whose items compare with the previous period, and the request counts, which section 16 takes as inputs. If R2 fails, repeat on OVHcloud object storage, then on Backblaze B2, and record which store ships. If none passes, flag the founder decision in section 6.
- [ ] **T0.3.10** (S, Sol) Postgres gate. Run 200 concurrent transactions over TLS through the Mesh pool. Check. Zero errors, latency in the report.
- [ ] **T0.3.11** (S, Sol) WebSocket gate. Hold 1,000 connections through Cloudflare and stream text frames to each. Check. Zero dropped connections in 10 minutes.

### E0.4 Staging infrastructure (section 15)

- [ ] **T0.4.1** (Founder) Open the OVHcloud US and Cloudflare accounts, register the domain, and create the R2 buckets in the `us` jurisdiction.
- [ ] **T0.4.2** (M, Sol) Write the OpenTofu project for a two-server staging footprint with vRack, firewall rules and DNS. Check. `tofu plan` is empty after `tofu apply`.
- [ ] **T0.4.3** (M, Sol) Configure hosts: admin access over WireGuard, disk encryption, ClickHouse, Postgres, and the TLS certificates for `gateway` and `api`. Check. `make smoke ENV=staging` passes.
- [ ] **T0.4.4** (S, Sol) Store secrets encrypted in the repo and deliver them as systemd credentials. Check. No process reads a secret from an environment file in plain text.
- [ ] **T0.4.5** (M, Sol) Write the deploy command: build, upload, switch the systemd unit, health check, roll back on failure. Check. A deliberately broken build rolls back by itself on staging.

## P1. Ingest to log viewer

### E1.1 Shapes and schema (sections 2 and 6)

- [x] **T1.1.1** (S, Sol, **shared**) Define `RawRecord` once in `lib/record` with JSON encode and decode. Check. Round-trip tests cover every field, including an object body. [Bind #20](https://github.com/snowdamiz/bind/pull/20).
- [ ] **T1.1.2** (M, Sol, **shared**) Postgres migrations for organizations, users, memberships, sessions, projects, environments, ingest keys and the audit log. Check. Migration tests run up and down.
- [ ] **T1.1.3** (S, Sol, **shared**) ClickHouse DDL for `logs` and `template_counts_1m` from the storage spike. Check. `make migrate` applies it on a clean node.

### E1.2 Codecs in Mesh (section 6, M21 and M22)

- [ ] **T1.2.1** (M, Sol) Finish gzip and zstd in Mesh (M21) for the gateway: request bodies and segment compression. Check. Round-trip tests, plus a rejection test for a decompression bomb over the size limit.
- [ ] **T1.2.2** (L, Sol) Protobuf decoding in Mesh (M22), then OTLP log decoding into `RawRecord` NDJSON with it. Check. Fixtures from the official OTLP examples decode to the expected records.
- [ ] **T1.2.3** (M, Sol) The detector catalog of section 14 as hand-written lexers in a Mesh module, `lib/redact`, with its conformance vectors. The gateway scrubber and the `llm` guard both call it. Check. A seeded corpus of 200 secrets and PII strings is fully masked, a clean corpus is unchanged, and every detector vector passes.

### E1.3 `gateway` (section 6)

- [ ] **T1.3.1** (M, Sol) `POST /v1/batch` with ingest key lookup from an in-memory copy of the key table. Check. A valid key returns 200, an unknown key 401, a revoked key 401 within 10 seconds of revocation.
- [ ] **T1.3.2** (M, Sol) `POST /otlp/v1/logs` for protobuf and JSON, with `partial_success`. Check. The OpenTelemetry Node and Swift exporters deliver logs in an integration test.
- [ ] **T1.3.3** (M, Sol) TLS in `gateway` and `api` with `HTTP.serve_tls`, the admission limit (M29) and the private listener for `/metrics` and `/healthz`. Check. Overload gets 503 with `Retry-After` and no dropped connection, and `/metrics` cannot be reached through Cloudflare.
- [ ] **T1.3.4** (M, Sol) Per-project token buckets and daily quotas in actors. Check. A flood from one project gets 429 with `Retry-After` while a second project is unaffected. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T1.3.5** (L, Sol) Streams and grouped flush (section 6). One stream per shard at `segments/<shard>/<gateway_id>/<boot_id>/<n>`, one PUT in flight per stream, flush at 500 ms, 8 MB or 350 held requests on the node, a trailer in every segment, a heartbeat segment after 30 idle seconds, and a `closed` segment on a clean stop. A failed PUT closes the stream and opens a new one. Check. Killing R2 access makes requests return 503, no request gets 200 for data that is not in the bucket, and no object name is ever written twice. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T1.3.6** (S, Sol) `batch_id` deduplication for 10 minutes. Check. A repeated batch is acknowledged and written once.
- [ ] **T1.3.7** (L, Sol) HTTP/2 through ALPN and gRPC in the Mesh HTTP server (M28), and `LogsService/Export` in `gateway`. Check. An OTLP/gRPC export succeeds end to end through Cloudflare.
- [ ] **T1.3.7** (S, Sol) The in-memory enforcement counter, accept and reject counts in each segment trailer, and the `/metrics` handler. Check. Trailer totals equal the bytes sent by a test client.

### E1.4 `loader` (section 6)

- [ ] **T1.4.0** (L, Sol) An executable model of the loading protocol of section 6 and a schedule simulator. The model covers streams, segments, ordinals, load units, chunks, partitions, completion marks, the lease epoch, pinned snapshots, `batches_seen`, the ledger, generations, the deletion journal and rollups. The simulator injects crashes, pauses, retries, late writes, backfills, deletions and restores at every step and checks the six invariants. State each invariant that fits the Mesh checker as a theorem over the model and prove it (section 17). Build it before any other loader task, and fix section 6 wherever the model shows it wrong. Check. One million random schedules run with no violation, `meshc verify` proves the invariants stated as theorems, and each defect that the three review rounds found is a named schedule that fails when its fix is removed.
- [ ] **T1.4.1** (L, Sol) Stream discovery, segment claim and the shard lease (section 6). The loader lists streams, claims segments with an ordinal from one Postgres sequence shared by all shards, ends dead streams, and computes the watermark. Every Postgres write is conditional on the lease epoch. Check. With two gateways and one delayed PUT, every segment gets one ordinal, the watermark never passes an unloaded segment, and an instance that lost the lease cannot write.
- [ ] **T1.4.2** (L, Sol) Load units (section 6). Record the unit, its segments and its pinned snapshot before any insert. Deduplicate batches through `batches_seen`. Drop out-of-window records by segment flush time. Insert chunks cut by record index with a token of unit, chunk and table, after a lease check. Record a completion mark per chunk and table. Before inserting an unmarked chunk, run the recovery check on `rec_seq` for each partition the chunk touches and insert only the missing partitions. Check. Killing the loader inside an insert that spans 20 daily partitions, killing it between the `logs` insert and the `events` insert, and replaying after the deduplication window has passed, all yield exact row counts with each `rec_seq` once per table. A batch that arrives in two segments is loaded once.
- [ ] **T1.4.3** (M, Sol) The finish transaction, the janitor and quarantine. Mark segments `done`, write `usage_ledger` rows and trailer counts, record the unit's row counts, and advance the watermark in one transaction. Delete segment objects 7 days after their unit is done. Quarantine a single record that fails to decode or insert, and a whole object only when it cannot be decompressed. Isolate a record that crashes the process. Check. A replayed unit adds no ledger row, one bad record among 1,000 leaves the other 1,000 loaded, a quarantined object is never deleted, and an unloaded segment is never deleted. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T1.4.4** (M, Sol) Lag and throughput metrics, the alert on the oldest unclaimed segment, the systemd watchdog on the lease, and the daily duplicate scan that removes extra copies of a `rec_seq` and marks rollup ranges dirty. Check. The lag metric rises when ClickHouse is stopped and falls after it returns, a segment left unclaimed for 10 minutes raises the alert, a loader stopped with SIGSTOP is killed within 60 seconds, and a duplicate block inserted by hand is found and removed.

### E1.5 Accounts in `api` (section 13)

- [ ] **T1.5.1** (M, Sol) GitHub OAuth sign-in. Check. A browser test signs in against a mock provider.
- [ ] **T1.5.2** (M, Sol) Email magic links through the email provider's HTTP API. Check. A link works once and expires.
- [ ] **T1.5.3** (M, Sol) Sessions, CSRF protection and sign-in rate limits. Check. A cross-site post is rejected, and the eleventh attempt in a minute is blocked.
- [ ] **T1.5.4** (M, Sol) Organizations, projects, environments and ingest key creation and rotation, each writing the audit log. Check. API tests cover every route and its audit row.
- [ ] **T1.5.5** (S, Sol) The `templates/` directory and the first message templates: the magic link email and the member invitation. A template is a text file with named slots that Mesh code fills. Check. Each template renders with fixture data and matches a stored snapshot.

### E1.6 Node SDK v0 (section 6, in `bind-oss`)

- [ ] **T1.6.1** (M, Sol) Queue, batching, gzip, retry with backoff, bounded memory with drop counts. Check. Tests against a fake server cover 429, 503, timeouts and a full queue.
- [ ] **T1.6.2** (M, Sol) The tagged-template and structured `log` API. Check. A record carries literal parts and typed values separately.
- [ ] **T1.6.3** (M, Sol) `console` patching, and pino and winston transports. Check. Each route delivers records in an example app.
- [ ] **T1.6.4** (S, Sol) Publish a prerelease to npm with ESM and CommonJS builds. Check. A fresh project installs and sends a log on Node 20, Bun and Deno.

### E1.7 Swift SDK v0 (section 6, in `bind-oss`)

- [ ] **T1.7.1** (M, Sol) The `Bind.log` API with the custom interpolation type and call-site capture. Check. A unit test reads literal parts, values, `#fileID` and `#line` from a call.
- [ ] **T1.7.2** (M, Sol) Batching, the offline queue, lifecycle flush, and budgets. Check. A simulator test goes offline, logs, comes back, and the server receives every record once.
- [ ] **T1.7.3** (S, Sol) The swift-log backend as a separate product. Check. A Vapor example on Linux delivers records in CI.
- [ ] **T1.7.4** (S, Sol) `PrivacyInfo.xcprivacy` and a Linux and iOS CI matrix. Check. Both targets build and test in CI.

### E1.8 Web shell (sections 7 and 13)

- [ ] **T1.8.1** (M, Opus) Vite and SolidJS 2 app, router, sign-in pages, project switcher, design tokens and base components. Check. A Playwright test signs in and switches projects.
- [ ] **T1.8.2** (M, Opus) Onboarding: stack picker, install snippet, and a live wait for the first log. Check. The page updates within 5 seconds of the first record.
- [ ] **T1.8.3** (L, Opus) The log stream page: filters, text search, live tail over WebSocket, virtual scrolling. Check. A browser test tails 1,000 lines per second without dropped frames in the list.
- [ ] **T1.8.4** (M, Sol) `query` module v0 with the `logs` kind. Check. A test proves a query for project A returns no row of project B.

### E1.9 Canary and demos (section 17)

- [ ] **T1.9.1** (M, Sol) A demo Node app and a demo Swift app with scripted traffic. Check. Both send logs to staging on a schedule.
- [ ] **T1.9.2** (S, Sol) The canary: send one marked record each minute and assert it is queryable in 30 seconds. Check. Stopping the loader makes the canary alert.

## P2. Templates without a model

### E2.1 Parser spec and runtimes (section 5)

- [x] **T2.1.1** (M, Sol) JSON Schema for `ParserSpec` and the event type schema in `bind-oss/spec`. Check. The example in section 5 validates, and ten malformed specs fail with clear messages. [Bind-OSS #4](https://github.com/snowdamiz/bind-oss/pull/4) · [schema test evidence](https://github.com/snowdamiz/bind-oss/actions/runs/45923734086/job/140260181694).
- [ ] **T2.1.2** (M, Sol) Golden vectors for every hole class and transform. Check. At least 300 vectors, each with a spec, an input and the expected output.
- [ ] **T2.1.3** (L, Sol) The Mesh runtime. Write a law for each hole-class lexer. A law the checker cannot take yet waits in `laws-pending/` under M17. Check. Every golden vector passes.
- [ ] **T2.1.4** (L, Sol) The TypeScript runtime in `runtime-ts`. Check. Every golden vector passes.
- [ ] **T2.1.5** (L, Sol) The SQL compiler, for `text` specs without a `json` hole, and for `object` and `args` specs. It refuses a spec with a `json` hole with a clear error. Check. For every golden vector it supports, the compiled ClickHouse expression returns the expected values, and each `json` vector is refused.
- [ ] **T2.1.6** (M, Sol) The differential fuzzer across the Mesh, TypeScript and SQL runtimes, 10 minutes per pull request and one hour nightly. Check. A nightly run finds no disagreement, and a seeded bug in one runtime is caught.

### E2.2 Matcher (section 6)

- [ ] **T2.2.1** (M, Sol) Tokenizer and prefix tree with typed wildcards and the tie-break rule. Check. Unit tests cover overlapping templates and variable-length holes.
- [ ] **T2.2.2** (M, Sol) The resolution order, with hash lookups for SDK templates and object shapes. Check. A record of each kind resolves by its expected route, visible in `records_by_route`.
- [ ] **T2.2.3** (M, Sol) Per-project actors and atomic bundle swaps on a new registry snapshot. Check. Publishing a template changes matching within 10 seconds with no dropped records.

### E2.3 Miner (section 6)

- [ ] **T2.3.1** (L, Sol) Drain from the paper, with class masking before clustering. Check. The grouping score on the generated corpus meets the target set in section 17.
- [ ] **T2.3.2** (S, Sol) Cluster samples, thresholds and new-shape rows in Postgres. Check. One job is created per cluster, not per record.

### E2.4 `registry` (section 5)

- [ ] **T2.4.1** (M, Sol, **shared**) Migrations for event types, fields, entities, templates, parser specs, live versions and shape clusters. Check. Migration tests pass.
- [ ] **T2.4.2** (M, Sol) The publish gate: run spec tests in the Mesh runtime and compare with the SQL result. Check. A spec with one failing test is refused.
- [ ] **T2.4.3** (M, Sol) Slot assignment with the no-reuse rule and the `extra` overflow. Check. A property test never assigns one slot to two live fields of an event type.
- [ ] **T2.4.4** (S, Sol) Snapshot versions and the read API for the loader. Check. The loader fetches only when the version changes.

### E2.5 Events and backfill (section 6)

- [ ] **T2.5.1** (S, Sol, **shared**) DDL for `events` and `event_counts_1m`. Check. Applied by `make migrate`.
- [ ] **T2.5.2** (M, Sol) The loader writes `events` rows with slots, `actor` and `account`. Check. A typed query over slot columns returns the values a spec test expects.
- [ ] **T2.5.3** (L, Sol) Generations, the two visibility lists, the frontier, and the rollup job (section 6). The loader records, at claim time, the frontier for each registry snapshot version. The `query` module applies pending generations and superseded versions to `events`. A worker job fills `event_counts_1m` from visible rows behind the watermark and refills every range in `rollup_dirty`. Check. Two templates of one event type and two live versions of one template are all visible in one query, a registry version that no unit pinned still gets a frontier, and after any dirty range drains, `event_counts_1m` equals the same query on `events`.
- [ ] **T2.5.4** (L, Sol) The fill job for a new or changed spec: rows below the frontier, written under a pending generation in day chunks with completion marks, verified, then cut over in one transaction, with the SQL path and the worker path for specs with a `json` hole. Check. Under steady traffic with late records, and with the job killed mid-chunk, each record of the template has exactly one visible `events` row, and `event_counts_1m` reports the same count before, during and after the cutover.

### E2.6 Web and evaluation

- [ ] **T2.6.1** (M, Opus) The templates page: counts, samples, first and last seen. Check. A browser test opens a template and sees its samples.
- [ ] **T2.6.2** (L, Opus) The spec editor with validation and an in-page test runner. Check. A user writes a spec by hand, publishes it, and sees typed events.
- [x] **T2.6.3** (L, Sol) The benchmark generator and the grouping scorer (section 17). It reads `CallSite` JSON, so it does not wait for the indexer. Check. `make eval-grouping` prints the four grouping metrics for Drain. [Bind #40](https://github.com/snowdamiz/bind/pull/40) · [measured reference baseline](../../evals/grouping/REPORT.md).
- [ ] **T2.6.4** (M, Sol) Brain from its paper behind the miner interface, and the miner comparison report (section 17). Check. `docs/gates/miner.md` gives both miners' scores over 5 shuffles and states which one ships.

## P3. Code intelligence

### E3.1 GitHub App (section 11)

- [ ] **T3.1.1** (Founder) Register the GitHub App with the four read permissions and the webhook secret.
- [ ] **T3.1.2** (M, Sol) RS256 signing and verification in Mesh's `Crypto` (M24), and JWTs with it. Check. A token signed in Mesh verifies with a standard library, and the reverse.
- [ ] **T3.1.3** (M, Sol) App JWTs and installation tokens scoped to named repositories. Check. A token for repo A cannot read repo B.
- [ ] **T3.1.4** (M, Sol) The webhook endpoint: verify the signature, enqueue a job, deduplicate by delivery ID, answer inside 10 seconds. Check. A replayed delivery creates no second job.
- [ ] **T3.1.5** (S, Sol) The redelivery job for failed deliveries. Check. A delivery dropped on purpose is processed after the job runs.
- [ ] **T3.1.6** (M, Opus and Sol) Install flow, repo selection and uninstall cleanup in the web app. The picker lists only the repositories that the connecting user can reach, read with the user token before it is dropped. Check. A user who can reach one repository of an installation cannot link another, and uninstalling deletes checkouts and marks the index stale.

### E3.2 Repo fetch (section 11)

- [ ] **T3.2.1** (L, Sol) A streaming tar reader (M25) and file writes past 16 MiB (M8) in Mesh, and tarball download at a commit. Check. A 500 MB repo unpacks inside the job's memory limit.
- [ ] **T3.2.2** (M, Sol) Incremental fetch of changed files through the compare API. Check. A push that changes three files downloads three files.
- [ ] **T3.2.3** (S, Sol) The 24-hour checkout cleaner and a GitHub rate-limit budget. Check. No checkout older than 24 hours exists after the job runs.

### E3.3 Tree-sitter in Mesh (section 4, M23)

- [ ] **T3.3.1** (L, Sol) A tree-sitter module in Mesh with grammar packages for TypeScript, TSX, JavaScript and Swift in `mesh-lang`, and a file-in, call-sites-out call in Bind. Check. Fixture files produce the expected `CallSite` JSON.
- [ ] **T3.3.2** (L, Sol) Skeleton reconstruction for every TypeScript and JavaScript construct in section 4. Check. One fixture per construct.
- [ ] **T3.3.3** (L, Sol) Skeleton reconstruction for every Swift construct in section 4. Check. One fixture per construct.

### E3.4 Indexer (section 4)

- [ ] **T3.4.1** (M, Sol, **shared**) Migrations for `callsites`, `repo_snapshots`, `services` and `releases`. Check. Migration tests pass.
- [ ] **T3.4.2** (L, Sol) The index job per commit, run in a durable job attempt. Check. A grammar crash on a bad file fails one attempt and not the worker.
- [ ] **T3.4.3** (L, Sol) Wrapper discovery as a fixpoint. Check. Fixtures with two levels of wrapper resolve to the outer call sites.
- [ ] **T3.4.4** (M, Sol) Service to path mapping with auto-detection. Check. A workspace monorepo fixture maps each package to a service.
- [ ] **T3.4.5** (M, Sol) Index at connect and re-index on push. Check. A pushed change to one log statement updates one `CallSite` row.

### E3.5 Alignment and releases (section 4)

- [ ] **T3.5.1** (M, Sol) Register call-site skeletons as templates. Check. A log emitted by the demo app matches a template that existed before the log was sent.
- [ ] **T3.5.2** (L, Sol) Align mined and SDK templates with skeletons, with the score and tie-breaks. Check. The alignment accuracy on the benchmark meets the section 17 target.
- [ ] **T3.5.3** (M, Sol) Map releases to commits from push events, deployment events and SDK values. Check. A record with a git SHA as `release` resolves to its commit.

### E3.6 SDK capture (section 6)

- [ ] **T3.6.1** (M, Sol) Node: sampled stack capture with source-map lookup. Check. A TypeScript example reports the `.ts` file and line, and the overhead benchmark stays under its budget.
- [ ] **T3.6.2** (M, Sol) Swift: the opt-in `OSLogStore` poller. Check. An iOS simulator test delivers `os.Logger` entries with format strings.
- [ ] **T3.6.3** (M, Sol) Swift: the `#log` macro product. Check. A record carries the source text of each interpolated expression.

### E3.7 Web and evaluation

- [ ] **T3.7.1** (M, Opus) Source links on templates and log lines, and the repo settings page. Check. A link opens the exact line at the indexed commit.
- [ ] **T3.7.2** (L, Sol) Call-site resolution evaluation on the benchmark repos for both languages, with the tree-sitter-swift parse-failure report. Check. `make eval-callsites` prints the rates, and `docs/gates/swift-parser.md` records the SwiftSyntax decision.
- [ ] **T3.7.3** (M, Sol) The captured-lines runner and the two-commit lineage set (section 17). Check. Captured lines from one repo's test suite are scored, and reworded statements between two commits are listed as lineage ground truth.

## P4. Structuring agent

### E4.1 `llm` module (sections 10 and 14)

- [ ] **T4.1.1** (Founder) Open the OpenRouter Business plan and apply the account and guardrail settings in section 14.
- [ ] **T4.1.2** (M, Sol) The client for `us.openrouter.ai` with the provider fields, tiers, retries and a timeout under 120 seconds. Check. An integration test receives a schema-valid reply, and a request with an empty allow list fails closed. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T4.1.3** (M, Sol) Metering to `llm_calls`, per-project budgets and the circuit breaker. Check. A project over budget gets no further calls, and the admin console shows the cost.
- [ ] **T4.1.4** (L, Sol) The redaction guard with typed placeholders and the fail-closed rule. Check. The seeded corpus never reaches the fake model endpoint unmasked, and a forced detector error blocks the call.
- [ ] **T4.1.5** (S, Sol) The nightly redaction canary scan over R2 segments, `logs`, `events` and captured model requests (section 17). Check. A canary planted on purpose is found and fails the run.

### E4.2 Structuring workflow (section 10)

- [ ] **T4.2.1** (L, Sol) Context assembly, batching, the prompt and the strict output schema. Check. Recorded inputs stay under the token budget.
- [ ] **T4.2.2** (L, Sol) The validator with the evidence rule, and confidence scoring. Check. A reply with an invented field is published without that field.
- [ ] **T4.2.3** (L, Sol) The escalation loop on the `strong` tier with its tools. Check. A shape with no aligned call site completes through the loop.
- [ ] **T4.2.4** (M, Sol) Event type assignment, lineage and entity linking with the value-overlap query. Check. A reworded log statement in the demo app joins its existing event type.
- [ ] **T4.2.5** (M, Sol) Lazy and eager scheduling with the onboarding budget. Check. Connecting the demo repo makes zero model calls until traffic arrives or the budgeted top set runs.

### E4.3 Review queue (section 5)

- [ ] **T4.3.1** (L, Opus) The review queue page with evidence, confidence, tests and parsed rows. Check. A browser test approves, edits, locks and rejects a spec.
- [ ] **T4.3.2** (M, Sol) User edits create `origin: user` versions that the agent cannot overwrite. Check. A later agent run leaves the edited field unchanged and files a suggestion.

### E4.4 Evaluation (section 17)

- [ ] **T4.4.1** (L, Sol) The gold set labeling tool and the first labeled set. Check. At least 500 labeled fields across the benchmark repos.
- [ ] **T4.4.2** (M, Sol) Field extraction and field-semantic accuracy runs, and the model selection run for both tiers. Check. `make eval-structuring` prints accuracy and cost per tier, and the chosen models are recorded in `docs/gates/models.md`.
- [ ] **T4.4.3** (S, Sol) A regression gate in CI on a fixed subset. Check. A deliberately worse prompt fails the gate.
- [ ] **T4.4.4** (Founder) Onboard the first design partners.

## P5. Query layer and primitives

### E5.1 Query IR (section 7)

- [ ] **T5.1.1** (M, Sol) JSON Schema for the IR and `ItemSpec`. Check. The examples in section 7 validate.
- [ ] **T5.1.2** (L, Sol, one task per kind) Compile each of the ten query kinds, with ID-to-slot resolution, the tenant predicate and the two visibility predicates of section 6. Check. Golden SQL tests, and each compiled query runs on the demo dataset.
- [ ] **T5.1.3** (M, Sol) Limits and the result cache keyed by query hash and time bucket. Check. A second identical request is served from cache and says how old it is.

### E5.2 Logical SQL (section 9)

- [ ] **T5.2.1** (M, Sol) The ClickHouse read role, row policy and settings constraints. Check. The isolation test fails every attempt to read another project.
- [ ] **T5.2.2** (M, Sol) The view prelude and the `EXPLAIN AST` check. Check. A query that names a base table is rejected before it runs.
- [ ] **T5.2.3** (M, Sol) The isolation case generator, built from the `api` route table and the chat tool registry, and the SQL attack corpus with its nightly mutator (section 17). Check. A new route with no isolation case fails CI.

### E5.3 Primitives (section 7)

- [ ] **T5.3.1** (M, Opus) The ECharts wrapper with theme, formats, resize, labels, one rule for `setOption` merges on live updates, and the shared keyboard layer of section 7. Check. Visual snapshots in light and dark, a live update test that keeps zoom and series order, and a keyboard-only test that steps through the points of every chart type and opens a drill-down.
- [ ] **T5.3.2** (L, Opus, one task per primitive) Each display primitive with loading, empty, error, partial and stale states. Check. A story page and a visual snapshot per state.
- [ ] **T5.3.3** (M, Opus) The five control primitives and page-level filter application. Check. Changing the time range re-queries every item on the page.
- [ ] **T5.3.4** (M, Opus) The inspect drawer, drill-down links and annotations. Check. The drawer shows the IR, the SQL and ten rows for every primitive.

### E5.4 Dashboard store and builder (section 7)

- [ ] **T5.4.1** (M, Sol, **shared**) Migrations for dashboards, revisions and the changelog. Check. Migration tests pass.
- [ ] **T5.4.2** (L, Sol) The six-step validation pipeline and the save API. Check. A spec that references a retired field is rejected with the reason.
- [ ] **T5.4.3** (M, Sol) Revisions, changelog entries and revert. Check. Reverting an entry restores the previous items in a new revision.
- [ ] **T5.4.4** (L, Opus) The manual builder: item forms, pages and sections, pin, and edit mode with `gridstack`. Check. A browser test builds a page by hand.
- [ ] **T5.4.5** (M, Opus) Accessibility tests for the in-house components and primitives. Check. Keyboard-only navigation completes the builder flow.

## P6. Dashboard agent (section 8)

- [ ] **T6.1** (M, Sol) The daily job that fills `field_stats` in Postgres, one capped aggregate query per event type (section 8). Check. Volume, cardinality, null rate and range exist for every field of the demo project.
- [ ] **T6.2** (M, Sol) The app profile job. Check. The profile for the demo repo names what the app does and its main entities.
- [ ] **T6.3** (L, Sol) The archetype catalog and the candidate generator. Check. One test per archetype with its trigger condition.
- [ ] **T6.4** (L, Sol) Ranking, the planning call, patch operations and validation. Check. A blank demo project gets its first pages, and every item passes the health check.
- [ ] **T6.5** (M, Sol) Clutter control: budgets, deduplication, minimum score and retirement. Check. Running the agent ten times on unchanged data adds nothing. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T6.6** (L, Sol and Opus) Ownership enforcement, the suggestions inbox and negative signals. Check. An agent run never changes a pinned or user-edited path, and a reverted change is not proposed again. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T6.7** (M, Sol) Triggers, debouncing, the change budget and the autonomy setting. Check. In suggest-only mode the dashboard changes only when a user accepts.
- [ ] **T6.8** (M, Opus) The changelog page. Check. Each entry shows what changed, why, and a working revert.
- [ ] **T6.9** (M, Sol) The rubric eval on the demo apps, judge calibration, and keep-rate instrumentation. The founder scores 30 dashboards to calibrate the judge. Check. `make eval-dashboard` prints the rubric score, the judge agrees with the founder on 80% of criteria, and the admin console shows the live keep rate.

## P7. Chat agent (section 9)

- [ ] **T7.1** (M, Sol) The chat WebSocket protocol, thread storage and context management. Check. A thread survives a page reload.
- [ ] **T7.2** (L, Sol, one task per tool) The ten tools. Check. Each tool has tests for limits and failure behavior.
- [ ] **T7.3** (L, Sol) Result references, value substitution and the number checker. Check. A reply that contains an invented number is rejected and retried.
- [ ] **T7.4** (L, Opus) The chat panel: streaming, inline primitives, inspect, and save to a page. Check. A browser test asks a question, sees a chart, and saves it.
- [ ] **T7.5** (M, Sol) Rate limits, budgets and prompt-injection tests with hostile log and code content. Check. Injected instructions in a log line change no tool call.
- [ ] **T7.6** (M, Sol) The question set and latency measurements. Check. `make eval-chat` prints correctness and latency against the section 9 targets.

## P8. Alerts (section 12)

- [ ] **T8.1** (M, Sol, **shared**) Migrations and the rule API. Check. Every rule type validates.
- [ ] **T8.2** (L, Sol) The evaluator with batching and the state machine. Check. Time-travel tests drive each rule type through all four states. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T8.3** (M, Sol) Incidents, acknowledgement, silences and maintenance windows. Check. A silenced rule fires no notification and still records state.
- [ ] **T8.4** (M, Sol) Email, Slack and signed webhook channels as `notify.send` jobs on Mesh `Jobs`, filling the templates of T8.7 (section 12). Check. A retried evaluation enqueues one job, a retried send is delivered once to receivers that honor `webhook-id`, and the retry schedule matches section 12.
- [ ] **T8.5** (M, Opus) The alert pages, test firing and history. Check. A browser test creates a rule, test-fires it, and sees the incident.
- [ ] **T8.6** (S, Sol) The starter set and agent suggestions. Check. A new project has the two starter rules.
- [ ] **T8.7** (S, Sol) Message templates for email and Slack: alert firing, alert resolved, drift finding, quota threshold, and ingestion stopped (sections 11 and 12). No template carries a log body. Check. Each template renders with fixture data and matches a stored snapshot.

## P9. Drift, edge mode and export

- [ ] **T9.1** (L, Sol) The drift analyzer on pull request events (section 11). Check. A pull request that changes a log statement in the demo repo produces a finding with the affected fields and items.
- [ ] **T9.2** (M, Opus and Sol) The drift inbox and notifications. Check. The finding appears in the web app and in Slack.
- [ ] **T9.3** (M, Sol) Pre-computed specs that activate when the commit lands. Check. The first record from the new release parses with the new spec.
- [ ] **T9.4** (L, Sol) The CLI: `login`, `pull`, `push`, `test`, `drift`, `suggest`, `doctor`, `tail`. Check. Each command has an end-to-end test against staging, and `bind drift` returns the documented exit codes.
- [ ] **T9.5** (L, Sol) Logging rewrite suggestions as diffs. Check. `bind suggest --apply` produces a patch that compiles in the demo repo.
- [ ] **T9.6** (M, Sol) Signed bundles from `GET /v1/config`: an Ed25519 online key that lasts 90 days, signed by one of two offline root keys that the SDKs pin (section 5). Check. A tampered bundle is rejected by both SDKs, and a bundle signed by a rotated online key is accepted without an SDK update.
- [ ] **T9.7** (L, Sol) Edge mode in the Node SDK. Check. With strict mode on, a packet capture shows no body text leaving the process.
- [ ] **T9.8** (L, Sol) The Swift runtime and edge mode in the Swift SDK. Check. The golden vectors pass on iOS and Linux, and the fuzzer includes Swift.
- [ ] **T9.9** (M, Sol) Gateway and loader handling of edge-parsed records: scrub `edge.fields`, turn inner tokens into final tags, validate field types, apply PII transforms to fields that hold no token, and write `edge` 1 on the row (sections 5 and 14). Check. A record with a wrong field type is rejected and counted, a raw email in an edge field is masked before the R2 write, and the same address sent through edge mode and through the hosted path gets one tag.

## P10. Commercial surface (section 13)

- [ ] **T10.1** (M, Sol) The usage pipeline from the loader's `usage_ledger` to `usage_hourly` to Stripe meter events, with reconciliation against rollups. Check. A month of synthetic usage produces the expected invoice, and a replayed segment adds nothing to it. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T10.2** (Founder) Open and verify Stripe, and register for sales tax.
- [ ] **T10.3** (L, Sol and Opus) Stripe products, checkout, the customer portal, webhooks, failed-payment handling and tax. Check. Test-mode runs cover upgrade, downgrade, failure and recovery.
- [ ] **T10.4** (M, Sol and Opus) Quotas, soft and hard caps, spend alerts and the fair-use cap on AI use. Opus builds the in-app banner. Check. A project at its hard cap gets 429 at the gateway and a banner in the app. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T10.5** (L, Sol) Teams, roles, the permission table and API tokens. Check. A test per role and route. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T10.6** (L, Opus) Settings pages for projects and organizations. Check. Each setting changes behavior in an end-to-end test.
- [ ] **T10.7** (L, Sol) Retention enforcement and deletion (sections 6 and 14): the deletion journal, lightweight deletes for a project and for one person, the loader's journal check, the second pass after in-flight units and generations finish, the deletion epoch in the cache key, and the monthly job that removes hidden rows from disk. Check. Deleted rows vanish from queries and from cached results at once, a load unit that was in flight during the request does not bring them back, a segment replay does not either, and after the monthly job they are gone from ClickHouse parts, Postgres and R2.
- [ ] **T10.8** (L, Opus and Sol) The admin console. Check. It shows margin per project and can stop a project's ingest and model calls.

## P11. Hardening (sections 14, 15, 17, 19)

- [ ] **T11.1** (L, Sol) The production footprint in OpenTofu: two ClickHouse replicas, three Keeper nodes, a Postgres replica. Check. Killing any one server loses no acknowledged record and keeps queries running.
- [ ] **T11.2** (M, Sol) Scheduled backups and an automated monthly restore drill. Check. The drill restores into a scratch node and compares counts.
- [ ] **T11.3** (M, Sol) Metrics, dashboards, paging, the canary in production, and the status page. Check. Each page-worthy alert in section 15 fires in a game day.
- [ ] **T11.4** (L, Sol) Load tests against every design target in section 6. Check. `docs/gates/load.md` shows each target met.
- [ ] **T11.5** (L, Sol) Failure tests: ClickHouse down, R2 down, a poisoned segment, a crashed loader, a full disk. Check. Each test's expected behavior is observed and recorded.
- [ ] **T11.6** (Founder) Book the penetration test. Approve the terms, privacy policy and data processing agreement.
- [ ] **T11.7** (L, Sol and Opus) Close penetration test findings. Publish the security page and the sub-processor list. Sol writes the text and Opus lays out the page. Check. No open finding above low severity.
- [ ] **T11.8** (L, Sol and Opus) The docs site with the quickstarts and the reference set in section 19. Check. A new developer follows each quickstart to a first dashboard in a recorded test.
- [ ] **T11.9** (M, Opus) Measure and tune onboarding. Check. Time to first dashboard on the demo repos is under 15 minutes.
- [ ] **T11.10** (M, Sol) Runbooks that an agent can execute with narrow permissions. Check. Each runbook is run once in staging.

## P12. Public launch (section 19)

- [ ] **T12.1** (M, Opus) The pricing page and open sign-up. Check. A new account reaches a paid plan without help.
- [ ] **T12.2** (Founder) Work through the public launch checklist in section 19.
- [ ] **T12.3** (S, Sol) The support inbox with agent-drafted replies for approval. Check. A test message produces a draft.

## The first two weeks

The goal of the first two weeks is one answer and one working path. The answer is whether Mesh carries the gateway and the loader. The path is a log line that travels from an SDK to a ClickHouse row on staging.

Four lanes run in parallel within the integration capacity of section 18. A lane is a group of related tasks, not a strict serial queue. On day one, eligible toolchain tasks, staging infrastructure code and the storage spike are prioritized. The compression gate is eligible when the toolchain image exists, and the dependent Mesh gates follow it as capacity permits. Mesh additions for P1 and P3 are also eligible on day one.

### Founder, first

- [ ] Open the OVHcloud US account and order two Rise servers for staging (T0.4.1). Order on day one, because delivery time is unknown.
- [ ] Open the Cloudflare account, register the domain, and create the three R2 buckets in the `us` jurisdiction (T0.4.1).
- [ ] Decide any upstream Mesh change outside the standing merge authority in section 18. The coordinator merges qualified, independently reviewed in-plan Mesh PRs; Bind takes qualifying upstream commits with the next hourly bump (D19).
- [ ] Write down the names of five candidate design partners.

### Lane A. Toolchain and repos

- [ ] T0.1.1 Create both repos.
- [ ] T0.1.2 Add the submodule at the newest `main`.
- [ ] T0.1.3 Build `meshc` in CI.
- [ ] T0.1.4 Publish the build image.
- [ ] T0.1.5 Ship the hello service.
- [ ] T0.1.6 Write `AGENTS.md`.
- [ ] T0.1.7 Add the CI gates.
- [ ] T0.1.8 Start the hourly Mesh bump job.
- [ ] T0.1.9 Add the law checks to CI.
- [ ] T0.2.1 Make `make dev` work.
- [ ] T0.2.2 Add the migration directories.

### Lane B. Mesh gates on the data path

- [ ] T0.3.6 Compression gate, first, because three other gates decode gzip.
- [ ] T0.3.1 Gateway gate.
- [ ] T0.3.2 Loader gate, then T0.3.3 if it fails.
- [ ] T0.3.4 R2 gate.
- [ ] T0.3.5 ClickHouse insert gate.
- [ ] T0.3.11 WebSocket gate.
- [ ] Write `docs/gates/summary.md`. State pass or fail for each gate and which fallback from section 18 applies.

### Lane C. Storage and jobs

- [ ] T0.3.8 Storage spike, and commit the final DDL.
- [ ] T0.3.9 Backup gate against R2.
- [ ] T0.3.12 Cold volume gate. Its result decides the price list in section 16.
- [ ] T0.3.10 Postgres gate.
- [ ] T0.3.7 Jobs soak.

### Lane D. Staging

- [ ] T0.4.2 OpenTofu for staging, as soon as the servers exist.
- [ ] T0.4.3 Host configuration.
- [ ] T0.4.4 Secrets.
- [ ] T0.4.5 The deploy command.

### Then, the first thin path

These tasks start as soon as their lane's gates pass.

- [ ] T1.1.1 `RawRecord`.
- [ ] T1.1.3 The `logs` DDL.
- [ ] T1.2.1 gzip and zstd in Mesh.
- [ ] T1.3.1 `POST /v1/batch` with a single hard-coded project key.
- [ ] T1.3.5 Streams and the grouped R2 write.
- [ ] T1.4.0 The loading protocol model and its simulator, before any loader code.
- [ ] T1.4.1 and T1.4.2 Stream discovery, the segment claim and load units for `logs`.
- [ ] T1.6.1 The Node SDK queue and sender.

### What exists at the end of the two weeks

- [ ] `docs/gates/summary.md` with a result for every gate, and a decision on the Mesh speed work that the loader gate calls for, on the backup target and on the object store for the cold volume.
- [ ] A Node script that calls the SDK, and a `SELECT` on staging ClickHouse that returns its log line.
- [ ] A list of every Mesh defect found, each with a reproduction and either a merged fix or a filed workaround.
- [ ] The final ClickHouse DDL and its measured compression ratio, which section 16's cost model takes as an input.
