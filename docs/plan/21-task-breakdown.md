# 21. Task breakdown and the first two weeks

This section turns the roadmap in section 18 into epics and tasks that an agent can pick up and finish. It ends with a checklist for the first two weeks.

Checked tasks have landed with evidence for their stated check. An open implementation or qualification pull request is not a completed task.

## How to run a task

1. Take one task. A task is one pull request unless it says otherwise. Before starting a work unit, name its acceptance check, merge scope, real dependencies, and terminal stop conditions, and check the decision under section 18.
2. Read the plan section named in the epic heading before you write code.
3. Stay inside the directories your track owns (section 18). A task marked **shared** adds to a schema directory or changes `RawRecord`. Each migration and each DDL change is its own new file with a timestamp in its name, so shared tasks run together. The coordinator orders two shared tasks only when both change the same table or both change `RawRecord`.
4. A task is done when its check ran against the real artifact and the pull request links the evidence: a test run, a log line, a screenshot, a report file. A passing compile is not a check.
5. If Mesh is the obstacle, fix Mesh. Bind dogfoods the language, so a broken part of Mesh is fixed as part of the task that found it. Follow the Mesh track rules in section 18, and write the reproduction first.
6. If the task adds pure decision logic in Mesh, add its law in the same pull request and keep its `meshc test` tests (section 17, D20). A genuinely unsupported law waits in `laws-pending/` with a Mesh task; a regression in a passing law is a Mesh fix.
7. Qualify on the recorded Mesh commit, following the hourly bump policy (D19). No Bind-native packages or front proxy (D21). Every worker queue uses durable Mesh `Jobs` (D22); the loader is the ordered sequencer of section 6, not a job queue.

Sizes are S (a single small change), M (a feature with tests) and L (several linked changes, still one reviewable unit). Split anything larger.

### Which model builds a task

Each task names its model after its size, as in `(M, Sol)`. Section 18 gives the rule and the exact settings. In short:

| Tag | Model | Builds |
| --- | --- | --- |
| Opus | Claude Opus 5.5 at `xhigh`; Gemini 4 Neon at `xhigh` when Claude quota is exhausted | Design and visual work, meaning anything a person sees or interacts with: the web app, the admin console, and the layout of public pages |
| Sol | GPT-6.2 Sol at `xhigh` | Everything else: the four services, the Mesh modules, Mesh migrations, fixes and additions to Mesh itself, SDKs, the CLI, infrastructure, ClickHouse DDL, evals, benchmarks, docs text, and the text of emails and Slack messages |

The `Opus` tag denotes the visual role. Its Neon fallback applies to implementation, retries, and fresh independent visual reviews under section 18. A task tagged with two models is two pull requests, split at the directory boundary. The first model named owns the task's check.

### Run eligible work within integration capacity

The coordinator starts tasks whose inputs exist within the integration capacity in section 18, each as its own subagent in its own worktree. Phases and epics do not gate unrelated work. A task marked "one task per kind", "per primitive" or "per tool" fans out within that capacity. Drain review, qualification and merge-ready changes first. Publish independently useful ready scope and merge under section 18. Record local holds and keep unrelated eligible roots moving. Task checks and completion criteria are unchanged.

## P0. Foundations and Mesh gates

### E0.1 Repos and toolchain (section 3)

- [x] **T0.1.1** (S, Sol) Create the `bind` repo (private when created; public since 2026-12-02, D10) and the public `bind-oss` repo with the directory layout from section 3. Check. CI runs a no-op job on both. [Bind](https://github.com/snowdamiz/bind/pull/1) · [Bind-OSS](https://github.com/snowdamiz/bind-oss/pull/1).
- [x] **T0.1.2** (S, Sol) Add `mesh-lang` as the `vendor/mesh` submodule at the newest `main`, with `branch = main` in `.gitmodules`. Record the policy of D19 in `docs/mesh-pin.md`. Check. `git submodule status` prints the commit that upstream `main` pointed at when the task ran. [Merged Bind #2](https://github.com/snowdamiz/bind/pull/2) · [#5](https://github.com/snowdamiz/bind/pull/5) · [#88](https://github.com/snowdamiz/bind/pull/88). Initial exact submodule status and current upstream-main pin 49be1d663c551694c16b42810f01e07805ee9c65 verified; branch policy and D19 note preserved. [Current checkout evidence](https://github.com/snowdamiz/bind/actions/runs/47440928172/job/145418145437).
- [x] **T0.1.3** (M, Sol) Build `meshc` from the submodule in CI with Rust and LLVM 21 for Linux x86_64, and cache the result (M1). Check. The `toolchain` job uploads `meshc` keyed by the commit that `vendor/mesh` records, and the uploaded `meshc --version` runs. [Merged Bind #5](https://github.com/snowdamiz/bind/pull/5) · [current pin #88](https://github.com/snowdamiz/bind/pull/88). Rust/LLVM 21 Linux x86_64 source build, exact-pin version, artifact upload and verified cache restoration passed; uploaded-artifact consumer ran meshc. [Toolchain evidence](https://github.com/snowdamiz/bind/actions/runs/47440928172/job/145418145437) · [consumer](https://github.com/snowdamiz/bind/actions/runs/47440928296/job/145426187431) · [cache](https://github.com/snowdamiz/bind/actions/runs/47464905336/job/145499172299).
- [x] **T0.1.4** (S, Sol) Publish a build image that holds the toolchain. Check. `docker run bind-build meshc --version` works on a clean machine. [Merged Bind #14](https://github.com/snowdamiz/bind/pull/14); [clean hosted image execution and digest publication](https://github.com/snowdamiz/bind/actions/runs/47447677574/job/145447180704) at Bind 4a6ee51f, Mesh 49be1d66.
- [x] **T0.1.5** (S, Sol) Add a Mesh service with `GET /healthz` and one test. Check. CI starts it and `curl` returns 200. [Merged Bind #3](https://github.com/snowdamiz/bind/pull/3) · [current pin #88](https://github.com/snowdamiz/bind/pull/88). All four real compiled services and gateway override returned HTTP 200 to curl; compiled health regression and orderly shutdown passed. [Health evidence](https://github.com/snowdamiz/bind/actions/runs/47440928275/job/145418146177).
- [ ] **T0.1.6** (S, Sol) Write `AGENTS.md`: track ownership, the shared-file rule, the Mesh fix procedure, the done rule above, the model for each kind of work, the bounded parallel execution and integration queue rules (section 18), the dogfooding rule that a broken part of Mesh gets fixed in Mesh, the rule that Bind builds on the newest Mesh `main` (D19), and the rule that pure Mesh logic gets laws and keeps its tests (D20). Check. The file exists and CI fails a pull request that edits two tracks' directories without the `shared` label.
- [ ] **T0.1.7** (S, Sol) Add CI gates: `meshc fmt` and `meshc lint`, secret scanning, `cargo audit` for `vendor/mesh`, and a license check. Check. A seeded secret fails the build.
- [ ] **T0.1.8** (S, Sol) The Mesh bump job (D19, M1). Every hour, CI compares `vendor/mesh` with upstream `main`. When `main` has moved, the job opens a pull request that moves the submodule, builds the toolchain and runs the full suite with the law checks. It merges the pull request when everything passes. A bump changes only the submodule commit, so it needs no model review. A failing bump opens a Mesh track task with the failing output. Check. A bump to a new upstream commit merges with no human step, and a bump to a commit that breaks a test stays open and opens the task.
- [x] **T0.1.9** (S, Sol) Law checks in CI (D20, section 17). On each `mesh` or `full` pull request (section 17), run every Mesh regression suite, `meshc verify . --json` in each Mesh package, and `--preserve` against a baseline that the trusted compiler builds from the base branch outside the candidate's checkout. Only verified ordinary `light` PRs skip the Mesh suite; exact D19 and other explicit qualification remain full. Nightly, run `--verdict --emit-proof` and replay the artifacts with `meshc replay --project`. Add the OTLP retry rule of section 6 to `lib/`, for the module that sends Bind's own logs (section 15), with its law and its `meshc test` regression test, as the first pair. Check. A pull request that deletes a law fails. So does one that changes a law without the `law-change` label. A seeded bug in the retry rule fails both `meshc verify` and `meshc test`. [Merged Bind #38](https://github.com/snowdamiz/bind/pull/38); original compiled OTLP retry pair and recorded failure-control gate qualified. [Current exact-tree trusted law job](https://github.com/snowdamiz/bind/actions/runs/47514322977/job/145656566114): 97/97 active requirements preserved, zero changes. [Actual scheduled laws job](https://github.com/snowdamiz/bind/actions/runs/47266964309/job/144820238075) issued 68/68 native independent verdicts and matched 68/68 project-bound independent replays; [official proof archive](https://github.com/snowdamiz/bind/actions/runs/47266964309/artifacts/15809687317) authenticated. The historical overall scheduled run was cancelled on its separate GC conformance lane; this evidence qualifies the law task only, not the full schedule or a nightly run at the current pin.

### E0.2 Local environment (section 6)

- [x] **T0.2.1** (M, Sol) `make dev` starts ClickHouse, Postgres, MinIO and four stub processes. Check. `make smoke` posts one record and reads it back from MinIO. [Merged Bind #15](https://github.com/snowdamiz/bind/pull/15) · [current pin #88](https://github.com/snowdamiz/bind/pull/88). Actual make dev starts all three stores and four native stubs; make smoke writes and reads the exact MinIO fixture record twice. [Local-stack evidence](https://github.com/snowdamiz/bind/actions/runs/47440928374/job/145424843335).
- [x] **T0.2.2** (M, Sol, **shared**) Add the Postgres migration directory and a versioned ClickHouse DDL directory with one apply command. Every migration and every DDL change is its own file with a timestamp in its name, so tasks that run in parallel never edit the same file. Check. Running `make migrate` twice changes nothing the second time, and two branches that each add a migration merge with no conflict. [Merged Bind #6](https://github.com/snowdamiz/bind/pull/6) · [#78](https://github.com/snowdamiz/bind/pull/78) · [#88](https://github.com/snowdamiz/bind/pull/88). Real two-database canonical make migrate second run unchanged schema, data and history; actual disjoint Git branch merge passed and distinct timestamped PostgreSQL migrations survived an actual landed branch merge unchanged. [Replay evidence](https://github.com/snowdamiz/bind/actions/runs/47441046045/job/145418547493) · [Merge ancestry](https://github.com/snowdamiz/bind/commit/ae09074323c8f6b03cf9526d501ab2b1f6d35d97).

### E0.3 Mesh gates (sections 6 and 18)

Each gate writes a report to `docs/gates/<name>.md` with the command, the machine, the Mesh commit, the numbers and a pass or fail line.

- [ ] **T0.3.1** (M, Sol) Gateway gate. A Mesh handler serving TLS with `HTTP.serve_tls` accepts 64 KiB gzip JSON posts and decodes them. Drive it at 2,000 requests per second for 10 minutes. Run it a second time with each request held as section 6 groups them: until a 500 ms timer, 8 MB, or 350 held requests on the node. Check. The report shows P50, P99 and the 503 rate against the target in section 18, and the highest rate the second run sustains with no refusal.
- [x] **T0.3.2** (M, Sol) Loader gate. A pure-Mesh tokenizer, prefix tree and extractor run over a generated corpus of 1 million lines and 500 templates. Check. The report shows lines per second per core against the 50,000 target. Evidence: [Bind #22](https://github.com/snowdamiz/bind/pull/22) native production kernel 1M × 5 / 500 templates, median 70,685.820 lines/s/core; [landed #101 named production gate](https://github.com/snowdamiz/bind/actions/runs/47529466587/job/145707104992) at Mesh ecae25a2, median 69,458.656 vs 50,000, all five qualifying rounds exact (990,000 hits, 10,000 expected misses, zero errors each). Synthetic kernel only; end-to-end loader/live acceptance remains open.
- [ ] **T0.3.3** (M, Sol) Only if T0.3.2 fails. Profile the loader kernel, fix the Mesh compiler or runtime where the time goes (M26), and measure again. Check. The report shows both numbers side by side and links the Mesh pull requests.
- [ ] **T0.3.4** (M, Sol) R2 gate. Sign requests with SigV4 in Mesh. Write and read 1,000 objects of 8 MB in a `us` jurisdiction bucket. From a second process, list a prefix with `start-after` while the first writes to it. Qualify conditional writes, exact-key confirmation, listing and sentinel/retirement behavior as in section 6. Check. Zero errors on successful operations, the report shows P50 and P99 for both operations, each confirmed append is visible to a listing immediately after confirmation, and neither a close sentinel nor a retirement marker can be overwritten by a delayed conditional append.
- [x] **T0.3.5** (S, Sol) ClickHouse insert gate. Insert blocks of 100,000 rows over HTTP from Mesh with a deduplication token, then replay the same blocks. Check. Exact identity membership and multiplicity do not change on replay. Token deduplication is a second guard, not the loader recovery contract (T1.4.2). [Merged Bind #7](https://github.com/snowdamiz/bind/pull/7); [exact-membership and multiplicity replay on pinned Mesh and ClickHouse](https://github.com/snowdamiz/bind/actions/runs/47440928179/job/145424622049).
- [ ] **T0.3.6** (M, Sol) Compression gate. Add gzip and zstd to Mesh with streaming decode and a size limit (M21), and call them from a Bind test. Check. A round trip passes in CI on Linux x86_64, and a decompression bomb is refused.
- [x] **T0.3.7** (M, Sol) Jobs soak (M13, D22). Run 100,000 durable jobs with injected failures and killed workers. Each job increments a counter idempotently. Exercise every `Jobs` feature Bind uses: `Jobs.enqueue_in` with a rolled-back transaction, `unique` and `request_key` conflicts, `effect_key`, queue control, `timeout_ms` of 150 seconds, `retry_after` and `snooze`, a cron schedule, `listen: true` wake-ups, both execution modes, and `Jobs.read_events`. Check. Every counter equals 1, no job is stuck, a rolled-back enqueue leaves no job, and each feature has a passing test. Each defect found is a Mesh fix (section 18). [Merged Bind #94](https://github.com/snowdamiz/bind/pull/94); [actual full hosted Jobs qualification](https://github.com/snowdamiz/bind/actions/runs/47476763545/job/145538201282) at the recorded Mesh pin: all 100,000 jobs completed with exact 100,000 counters, effects, and receipts, zero invariant violations, incomplete jobs or outstanding leases; all 15 named feature checks passed. [Sealed hosted result artifact](https://github.com/snowdamiz/bind/actions/runs/47476763545/artifacts/15913469919).
- [ ] **T0.3.8** (L, Sol) Storage spike. Apply the `logs` and `events` DDL from section 6 on the pinned ClickHouse version and load 100 GB of synthetic data. Check. The report gives the compression ratio, confirms the column-based TTL and the `text` index work, and compares a slot-column query with the same query on a map column. It also proves the tenant mechanism of section 9: a row policy on a custom setting, sent with `readonly=1`, returns one project's rows and refuses a statement that tries to change the setting. The final DDL is committed.
- [ ] **T0.3.9** (M, Sol) Backup gate. Run `BACKUP ... TO S3` against R2 and restore into an empty node. Check. Exact identity membership and multiplicity match the backup fixture. If the gate fails, repeat it against OVHcloud object storage and record the outcome. Cross-store recovery qualification is T11.2.
- [ ] **T0.3.12** (M, Sol) Cold volume gate. Put the `events` table's `cold` volume on an R2 disk in the `us` jurisdiction. Move 60-day-old parts, merge them, read them through the cache, run a lightweight delete and then `APPLY DELETED MASK` on a table that mixes many projects, and restore from a backup. Count the R2 requests each step makes. Check. Every step succeeds, and the report gives the latency of a 13-month field query, the latency of a dashboard page whose items compare with the previous period, and the request counts, which section 16 takes as inputs. If R2 fails, repeat on OVHcloud object storage, then on Backblaze B2, and record which store ships. If none passes, flag the founder decision in section 6.
- [x] **T0.3.10** (S, Sol) Postgres gate. Run 200 concurrent transactions over TLS through the Mesh pool. Check. Zero errors, latency in the report. Landed [#19](https://github.com/snowdamiz/bind/pull/19); [current-pin PostgreSQL 18.7 pool gate](https://github.com/snowdamiz/bind/actions/runs/47440928164/job/145424683468) observed 200 simultaneous open TLS transactions and committed/persisted exact IDs with zero errors. [Latency report](https://github.com/snowdamiz/bind/actions/runs/47440928164/artifacts/15898759237): P50/P99 48.451/61.401 ms including barrier, 1.010/1.551 ms excluding barrier.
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
- [x] **T1.1.2** (M, Sol, **shared**) Postgres migrations for organizations, users, memberships, sessions, projects, environments, ingest keys and the audit log. Check. Migration tests run up and down. [Merged Bind #8](https://github.com/snowdamiz/bind/pull/8) · [current pin #88](https://github.com/snowdamiz/bind/pull/88). All eight named tables and audit-retention migrations present; actual PostgreSQL 18.7 up, down and reapply passed. [Tenant migration evidence](https://github.com/snowdamiz/bind/actions/runs/47441143770/job/145418886187).
- [x] **T1.1.3** (S, Sol, **shared**) ClickHouse DDL for `logs` and `template_counts_1m` from the storage spike, including independently persisted `parse_origin` of section 6. Check. `make migrate` applies it on a clean node; historical rows with unverified origin remain unknown, not implicitly hosted. [Merged bind #78](https://github.com/snowdamiz/bind/pull/78). Clean and historical canonical migration, unknown historical origin and replay passed. [Acceptance evidence](https://github.com/snowdamiz/bind/actions/runs/47332347786/job/145038923231).

### E1.2 Codecs in Mesh (section 6, M21 and M22)

- [ ] **T1.2.1** (M, Sol) Finish gzip and zstd in Mesh (M21) for the gateway: request bodies and segment compression. Check. Round-trip tests, plus a rejection test for a decompression bomb over the size limit.
- [ ] **T1.2.2** (L, Sol) Protobuf decoding in Mesh (M22), then OTLP log decoding into `RawRecord` NDJSON with it. Check. Fixtures from the official OTLP examples decode to the expected records.
- [ ] **T1.2.3** (M, Sol) The detector catalog of section 14 as hand-written lexers in a Mesh module, `lib/redact`, with its conformance vectors. The gateway scrubber and the `llm` guard both call it. Check. A seeded corpus of 200 secrets and PII strings is fully masked, a clean corpus is unchanged, and every detector vector passes.

### E1.3 `gateway` (section 6)

- [ ] **T1.3.1** (M, Sol) `POST /v1/batch` with ingest key lookup from an in-memory copy of the key table. Check. A valid key returns 200, an unknown key 401, a revoked key 401 within 10 seconds of revocation.
- [ ] **T1.3.2** (M, Sol) `POST /otlp/v1/logs` for protobuf and JSON, with `partial_success`. Check. The OpenTelemetry Node and Swift exporters deliver logs in an integration test.
- [ ] **T1.3.3** (M, Sol) TLS in `gateway` and `api` with `HTTP.serve_tls`, the admission limit (M29) and the private listener for `/metrics` and `/healthz`. Check. Overload gets 503 with `Retry-After` and no dropped connection, and `/metrics` cannot be reached through Cloudflare.
- [ ] **T1.3.4** (M, Sol) Per-project token buckets and daily quotas in actors. Check. A flood from one project gets 429 with `Retry-After` while a second project is unaffected. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T1.3.5** (L, Sol) Streams and grouped flush (section 6). Establish qualified durable registration, initial floor and append authority for one stream per shard before appending at `segments/<shard>/<gateway_id>/<boot_id>/<n>.slot`. Serialize logical appends using conditional PUT and exact-key confirmation; flush at 500 ms, 8 MB or 350 held requests on the node, with a trailer in every segment, a heartbeat after 30 idle seconds and a confirmed `closed` segment on a clean stop. An unconfirmed append after the same-slot retry abandons the stream; register a new one. Check. Killing R2 access makes requests return 503, no request gets 200 for unconfirmed data, a lost response is resolved by exact-key confirmation, and each slot admits at most one data append. Check that registration floors and the cached-key Postgres-outage behavior follow section 6, including withholding 200 when the registration or authority cannot be established across primary loss. Exercise a lost registration with and without a surviving orphan slot. The supported failover must recover the original registration or prohibit the unsafe append; unknown completeness freezes the affected scope (T11.1). Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T1.3.6** (S, Sol) Ten-minute gateway cache of confirmed durable batches, keyed by project and `batch_id` (section 6). Check. A repeated confirmed batch on the same gateway is acknowledged without another write while registration/authority evidence is valid; uncertain failover invalidates the cached acknowledgement until qualified. Cross-node retries and copies beyond the cache lifetime are handled by the durable owner in T1.4.2.
- [ ] **T1.3.7** (L, Sol) HTTP/2 through ALPN and gRPC in the Mesh HTTP server (M28), and `LogsService/Export` in `gateway`. Check. An OTLP/gRPC export succeeds end to end through Cloudflare.
- [ ] **T1.3.7** (S, Sol) The in-memory enforcement counter, accept and reject counts in each segment trailer, and the `/metrics` handler. Check. Trailer totals equal the bytes sent by a test client.

### E1.4 `loader` (section 6)

- [ ] **T1.4.0** (L, Sol) Requalify the executable model and schedule simulator of section 6, using the historical corrected model as a starting point. Cover streams, segments, ordinals, units, pinned snapshot/policy/target state, durable project batch owners beyond cache eviction, prepared manifests, fenced admitted attempts, exact partition membership, completion marks, the ledger, pending generations and exact frozen replacement membership, expiry, the deletion journal and rollup revisions. Model loss of committed Postgres metadata separately from atomic commits, including registrations before any slot, selected owners beyond source retirement, admitted writes/finish, deletion and visibility state. Model provenance and fail-closed privacy restrictions during correction, replay and restore without assuming a remedy. Inject crashes, pauses, retries, late writes, backfills, expiry, deletions, metadata rollback and restores at every step; check the six invariants and fail-closed behavior outside the qualified metadata boundary. State each invariant that fits the Mesh checker as a theorem over the model and prove it (section 17). Check. One million random schedules run with no violation, `meshc verify` proves the modeled theorems, and each defect from the three review rounds, including expiry after generation open, has a named schedule that fails when its fix is removed. Add negative controls for a consistent restored image with missing metadata and for unsafe replay under superseded PII policy. Requalify before relying on the loader implementation. Run real-loader CI replay and the store qualification gates on the recorded Mesh commit; bounded simulation alone does not qualify the stores.
- [ ] **T1.4.1** (L, Sol) Registered-stream discovery, segment claim, shard lease and stream closure (section 6). Claim consecutive slots with ordinals from one Postgres sequence shared by all shards. Fence a dead stream with the conditional close sentinel and listing evidence; advance the exclusive watermark using registration floors and loaded trailers until retirement commits. Every loader Postgres write checks the lease epoch. Establish and reconcile metadata completeness as in section 6, including R2 prefixes not in the restored registry, registered but empty streams, original ordinals, unretired cursors and watermark floor; never progress on a partial registry. Check. With two gateways and a delayed PUT, both outcomes of the sentinel race settle correctly, every committed data slot gets one ordinal, the watermark never passes an unloaded or still-writable slot or moves back, and a stale epoch cannot record progress.
- [ ] **T1.4.2** (L, Sol) Load units and fenced write recovery (section 6). Pin each unit's snapshot, per-project retention, parser/redaction policy and target incarnation. Select and retain one durable `batches_seen` owner per project and batch ID for the project's lifetime, including the exact ordinal and batch position; the seven-day cache only saves lookups. Qualify owner durability through commit loss/promotion or exact recovery, including after original data has retired; a missing owner on an unverified database blocks selection. Drop out-of-window records by segment flush time using the pinned retention. Persist prepared outputs, accepted input provenance (including non-strict edge mode with source), dispositions and exact membership for chunks cut by original record index before admitting writes, with tokens scoped to target incarnation, unit, chunk, table, partition and exact identity subset. Admit with durable attempt IDs under the epoch and target fence; drain earlier attempts to positive terminal evidence or a qualified barrier, then probe the authoritative target for exact membership and multiplicity by project, table, generation and partition (including unexpected partitions and rows). Repair only missing identities and mark completion once writes settle and membership agrees; coordinate expiry and deletion so probes remain valid. Check. Crashes across 20 daily partitions and between tables, a lost response followed by takeover, replica lag, stale epoch rejection, token expiry/eviction, ordinary registry and pinned-policy changes during retry (subject to the fail-closed PII restriction of section 14), and same-project copies delayed beyond the hot cache (including a batch ID also used by a different project) yield the exact eligible identities and original prepared values, with no extra or misplaced rows. Qualify the writer fence, its exclusive credential and terminal-evidence gate on the recorded Mesh commit (D19, D21); unresolved attempts or missing metadata completeness evidence block recovery. Check losing committed owners and attempts with a test-driver oracle outside Postgres; never select a replacement owner on lookup miss or replay unsafe pinned bytes. Size the durable owner index before rollout as required by section 6.
- [ ] **T1.4.3** (M, Sol) The finish transaction, durable janitor job and quarantine (section 6). Require terminal writes and all expected marks, record dispositions, mark segments `done`, write `usage_ledger` rows and trailer counts, and advance the watermark in one fenced transaction. Charge eligible selected records only at first finish, serialized with deletion commits and subject to the hard cap. Only with independently established metadata completeness and qualified durable finish, owner and ledger state, conditionally retire eligible payloads 7 days after the unit is done, preserving occupied slot keys and close sentinels. Quarantine only proven deterministic record failures, or an unreadable whole segment; isolate repeated crashes without assuming an unresolved insert failed. Check. A replay adds no charge, one bad record among 1,001 leaves the other 1,000 loaded, quarantined, unloaded and recovery-needed payloads are not retired, and a late PUT cannot revive retired slots. An incomplete or rolled-back metadata image cannot advance the watermark, bill again or authorize retirement. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T1.4.4** (M, Sol) Lag and throughput metrics, the alert on the oldest unclaimed segment, the systemd watchdog on the lease, and the daily durable duplicate repair job that fences writes and marks rollup ranges dirty before removing extra copies of a `rec_seq` (per table and event generation). Check. The lag metric rises when ClickHouse is stopped and falls after it returns, a segment left unclaimed for 10 minutes raises the alert, a loader stopped with SIGSTOP is killed within 60 seconds, and a duplicate block inserted by hand is found and repaired without exposing a stale rollup.

### E1.5 Accounts in `api` (section 13)

- [x] **T1.5.1** (M, Sol) GitHub OAuth sign-in. Check. A browser test signs in against a mock provider. [Merged bind #84](https://github.com/snowdamiz/bind/pull/84). Independent normal mock-provider Chromium sign-in and actual integration gates passed. [Acceptance evidence](https://github.com/snowdamiz/bind/blob/46719310f08dfbef7e6def6c46fee435379578ab/docs/gates/github-oauth.md).
- [x] **T1.5.2** (M, Sol) Email magic links through the email provider's HTTP API. Check. A link works once and expires. [Merged bind #85](https://github.com/snowdamiz/bind/pull/85). Independent mock email-provider lifecycle passed one-use and elapsed-expiry acceptance. [Acceptance evidence](https://github.com/snowdamiz/bind/blob/46719310f08dfbef7e6def6c46fee435379578ab/docs/gates/email-magiclink.md).
- [x] **T1.5.3** (M, Sol) Sessions, CSRF protection and sign-in rate limits. Check. A cross-site post is rejected, and the eleventh attempt in a minute is blocked. [Merged Bind #63](https://github.com/snowdamiz/bind/pull/63), integrated in current native sign-in paths. [Exact-pin #88 disposable session qualification](https://github.com/snowdamiz/bind/actions/runs/47440928251/job/145424650382) passed the session lifecycle and the named CSRF rejection and eleventh-attempt rate-limit checks; scoped to the session layer and existing sign-in integration.
- [ ] **T1.5.4** (M, Sol) Organizations, projects, environments and ingest key creation and rotation, each writing the audit log. Check. API tests cover every route and its audit row.
- [x] **T1.5.5** (S, Sol) The `templates/` directory and the first message templates: the magic link email and the member invitation. A template is a text file with named slots that Mesh code fills. Check. Each template renders with fixture data and matches a stored snapshot. [Merged Bind #4](https://github.com/snowdamiz/bind/pull/4) · [#81](https://github.com/snowdamiz/bind/pull/81). Compiled Mesh renders both original named-slot fixture texts to exact repository snapshots on the current pin. [Compiled snapshot evidence](https://github.com/snowdamiz/bind/actions/runs/47440928172/job/145418145437).

### E1.6 Node SDK v0 (section 6, in `bind-oss`)

- [x] **T1.6.1** (M, Sol) Queue, batching, gzip, retry with backoff, bounded memory with drop counts. Check. Tests against a fake server cover 429, 503, timeouts and a full queue. Landed OSS #3 and #7; [Vitest qualification](https://github.com/snowdamiz/bind-oss/actions/runs/46728235990) passed 43/43 on Node 20 and 22, including fake-gateway 429/503, timeout and queue-overflow checks; [current-tree regression](https://github.com/snowdamiz/bind-oss/actions/runs/47441426949) passed 94/94 each.
- [x] **T1.6.2** (M, Sol) The tagged-template and structured `log` API. Check. A record carries literal parts and typed values separately. Landed OSS #8; [typed capture qualification](https://github.com/snowdamiz/bind-oss/actions/runs/46745220701) passed 69/69 on Node 20 and 22 with exact typed gzip record assertions; [current-tree regression](https://github.com/snowdamiz/bind-oss/actions/runs/47441426949) passed 94/94 each.
- [x] **T1.6.3** (M, Sol) `console` patching, and pino and winston transports. Check. Each route delivers records in an example app. [Bind-OSS #16](https://github.com/snowdamiz/bind-oss/pull/16). [Node SDK qualification](https://github.com/snowdamiz/bind-oss/actions/runs/47441426949): 94/94 on both pinned runtimes; three actual example apps delivered seven records across three gzip requests. npm prerelease remains T1.6.4.
- [ ] **T1.6.4** (S, Sol) Publish a prerelease to npm with ESM and CommonJS builds. Check. A fresh project installs and sends a log on Node 20, Bun and Deno.

### E1.7 Swift SDK v0 (section 6, in `bind-oss`)

- [x] **T1.7.1** (M, Sol) The `Bind.log` API with the custom interpolation type and call-site capture. Check. A unit test reads literal parts, values, `#fileID` and `#line` from a call. Landed OSS #2; [Swift qualification](https://github.com/snowdamiz/bind-oss/actions/runs/46721623550/attempts/3) passed 21 XCTest cases on macOS and Linux including the literal/value/fileID/line wire test; [later matching Swift subtree](https://github.com/snowdamiz/bind-oss/actions/runs/47405483023) passed that test on both.
- [x] **T1.7.2** (M, Sol) Batching, the offline queue, lifecycle flush, and budgets. Check. A simulator test goes offline, logs, comes back, and the server receives every record once. [Merged bind-oss #11](https://github.com/snowdamiz/bind-oss/pull/11). Independent simulator offline/reconnect delivered 35 records exactly once; hosted core integration passed. [Acceptance evidence](https://github.com/snowdamiz/bind-oss/actions/runs/47267143703).
- [x] **T1.7.3** (S, Sol) The swift-log backend as a separate product. Check. A Vapor example on Linux delivers records in CI. [Merged bind-oss #12](https://github.com/snowdamiz/bind-oss/pull/12). Separate SwiftLog product; real hosted Linux Vapor example delivered three records in one gzip batch. [Acceptance evidence](https://github.com/snowdamiz/bind-oss/actions/runs/47278946751/job/144859513985).
- [x] **T1.7.4** (S, Sol) `PrivacyInfo.xcprivacy` and a Linux and iOS CI matrix. Check. Both targets build and test in CI. [Merged bind-oss #13](https://github.com/snowdamiz/bind-oss/pull/13). Bundled manifest and actual Linux/iOS build-and-test CI passed. [Acceptance evidence](https://github.com/snowdamiz/bind-oss/actions/runs/47283480990/job/144874436939).

### E1.8 Web shell (sections 7 and 13)

- [x] **T1.8.1** (M, Opus) Vite and SolidJS 2 app, router, sign-in pages, project switcher, design tokens and base components. Check. A Playwright test signs in and switches projects. Landed [#12](https://github.com/snowdamiz/bind/pull/12) and [#42](https://github.com/snowdamiz/bind/pull/42). [Hosted exact-tree product browser acceptance](https://github.com/snowdamiz/bind/actions/runs/47529547390/job/145703442580): Chromium and WebKit sign in via the fixture API and switch projects through the real frontend; URL, reload/history, keyboard, email and mobile positives passed. AGENTS permits web API stubs; not live-auth or production integration qualification.
- [ ] **T1.8.2** (M, Opus) Onboarding: stack picker, install snippet, and a live wait for the first log. Check. The page updates within 5 seconds of the first record.
- [ ] **T1.8.3** (L, Opus) The log stream page: filters, text search, live tail over WebSocket, virtual scrolling. Check. A browser test tails 1,000 lines per second without dropped frames in the list.
- [x] **T1.8.4** (M, Sol) `query` module v0 with the `logs` kind. Check. A test proves a query for project A returns no row of project B. [Merged bind #80](https://github.com/snowdamiz/bind/pull/80). Hosted compiled logs v0 fixture proves project A/B positive membership and isolation. [Acceptance evidence](https://github.com/snowdamiz/bind/actions/runs/47320692032/job/144999482094).

### E1.9 Canary and demos (section 17)

- [ ] **T1.9.1** (M, Sol) A demo Node app and a demo Swift app with scripted traffic. Check. Both send logs to staging on a schedule.
- [ ] **T1.9.2** (S, Sol) The canary: send one marked record each minute and assert it is queryable in 30 seconds. Check. Stopping the loader makes the canary alert.

## P2. Templates without a model

### E2.1 Parser spec and runtimes (section 5)

- [x] **T2.1.1** (M, Sol) JSON Schema for `ParserSpec` and the event type schema in `bind-oss/spec`. Check. The example in section 5 validates, and ten malformed specs fail with clear messages. [Bind-OSS #4](https://github.com/snowdamiz/bind-oss/pull/4) · [schema test evidence](https://github.com/snowdamiz/bind-oss/actions/runs/45923734086/job/140260181694).
- [x] **T2.1.2** (M, Sol) Golden vectors for every hole class and transform. Check. At least 300 vectors, each with a spec, an input and the expected output. [Merged Bind-OSS #5](https://github.com/snowdamiz/bind-oss/pull/5) and [current 933-vector corpus validation/regeneration](https://github.com/snowdamiz/bind-oss/actions/runs/47443679326/job/145427586315); all required classes and transforms covered.
- [x] **T2.1.3** (L, Sol) The Mesh runtime. Write a law for each hole-class lexer. A law the checker cannot take yet waits in `laws-pending/` under M17. Check. Every golden vector passes. Landed [Bind #105](https://github.com/snowdamiz/bind/pull/105). All 11 hole classes have 10 distinct lexer contracts: nine new and the unchanged shared numeric contract. The [current hosted laws and normal/GC conformance](https://github.com/snowdamiz/bind/actions/runs/47568764305) passed, with 933/933 golden vectors in each mode and successful runs of all three disjoint GC workers and both joins. The gate preserved 97 existing active laws. The nine new pending obligations returned genuine `V0003` unsupported verdicts under M17 and remain unproved.
- [ ] **T2.1.4** (L, Sol) The TypeScript runtime in `runtime-ts`. Check. Every golden vector passes.
- [ ] **T2.1.5** (L, Sol) The SQL compiler, for `text` specs without a `json` hole, and for `object` and `args` specs. It refuses a spec with a `json` hole with a clear error. Check. For every golden vector it supports, the compiled ClickHouse expression returns the expected values, and each `json` vector is refused.
- [ ] **T2.1.6** (M, Sol) The differential fuzzer across the Mesh, TypeScript and SQL runtimes (section 17). Run the full golden, seeded and historical comparisons and the normal and GC conformance lanes on `full` PRs. Use 180 seconds of sustained fuzz for verified ordinary parser-impact PRs with no critical paths, 600 seconds for other full PRs, manual and exact reusable qualification (including D19), and 3600 seconds nightly without an explicit checkout ref or for an owning direct PR with the `parser-full-qualification` label. Verified `light` and `mesh` PRs skip the standalone parser lanes. Check. A nightly run finds no disagreement, and a seeded bug in one runtime is caught.

### E2.2 Matcher (section 6)

- [x] **T2.2.1** (M, Sol) Tokenizer and prefix tree with typed wildcards and the tie-break rule. Check. Unit tests cover overlapping templates and variable-length holes. [Merged Bind #29](https://github.com/snowdamiz/bind/pull/29); [33 compiled tokenizer and trie functional regressions](https://github.com/snowdamiz/bind/actions/runs/47447677654/job/145441178753) at Mesh 49be1d66.
- [x] **T2.2.2** (M, Sol) The resolution order, with hash lookups for SDK templates and object shapes. Check. A record of each kind resolves by its expected route, visible in `records_by_route`. [Merged Bind #46](https://github.com/snowdamiz/bind/pull/46); [native resolver regressions and seven-route records_by_route fixture](https://github.com/snowdamiz/bind/actions/runs/47447677654/job/145441178753).
- [ ] **T2.2.3** (M, Sol) Per-project actors and atomic bundle swaps on a new registry snapshot. Check. Publishing a template changes matching within 10 seconds with no dropped records.

### E2.3 Miner (section 6)

- [ ] **T2.3.1** (L, Sol) Drain from the paper, with class masking before clustering. Check. The grouping score on the generated corpus meets the target set in section 17.
- [ ] **T2.3.2** (S, Sol) Cluster samples, thresholds and new-shape rows in Postgres. Check. One job is created per cluster, not per record.

### E2.4 `registry` (section 5)

- [x] **T2.4.1** (M, Sol, **shared**) Migrations for event types, fields, entities, templates, parser specs, live versions and shape clusters. Check. Migration tests pass. Landed [#51](https://github.com/snowdamiz/bind/pull/51); [PostgreSQL 18.7 registry migration qualification](https://github.com/snowdamiz/bind/actions/runs/46726214714/job/142924798834) and [current-tree rerun](https://github.com/snowdamiz/bind/actions/runs/47441140534/job/145418875446) passed apply, replay and rollback/reapply.
- [ ] **T2.4.2** (M, Sol) The publish gate: run spec tests in the Mesh runtime and compare with the SQL result. Check. A spec with one failing test is refused.
- [x] **T2.4.3** (M, Sol) Slot assignment with the no-reuse rule and the `extra` overflow. Check. A property test never assigns one slot to two live fields of an event type. Landed [#43](https://github.com/snowdamiz/bind/pull/43); [compiled slot property and regressions](https://github.com/snowdamiz/bind/actions/runs/47473124388/job/145526189839) passed 12/12, including 24 seeds × nine publications with no historical exclusive-slot reuse and stable per-field extra keys.
- [ ] **T2.4.4** (S, Sol) Snapshot versions and the read API for the loader. Check. The loader fetches only when the version changes.

### E2.5 Events and backfill (section 6)

- [x] **T2.5.1** (S, Sol, **shared**) DDL for `events` and `event_counts_1m`. Check. Applied by `make migrate`. Landed canonical events and event_counts_1m DDL in [#49](https://github.com/snowdamiz/bind/pull/49); [actual make migrate](https://github.com/snowdamiz/bind/actions/runs/46819777921/job/143250321354) applied both, replay unchanged; [29-file literal rerun](https://github.com/snowdamiz/bind/actions/runs/47464905275/job/145499171941) and [exact-current canonical history](https://github.com/snowdamiz/bind/actions/runs/47473124322/job/145526479796) corroborate.
- [ ] **T2.5.2** (M, Sol) The loader writes `events` rows with slots, `actor` and `account`. Persist verified input provenance in the load manifest and `logs.parse_origin`, independently of the event row. Check. A typed query over slot columns returns the values a spec test expects; hosted, strict edge and non-strict edge inputs retain correct provenance even without a surviving event.
- [ ] **T2.5.3** (L, Sol) Generations, exact replacement visibility, the frontier and durable rollup jobs (section 6). The loader records the frontier at claim time, including skipped snapshot versions. The `query` module hides pending generations and only the older parses covered by published replacement membership. Keep that membership while any read or restore can encounter the older parses. Require recoverable publication/revision metadata and current restrictions before exposing data across failover (sections 6 and 14). Build `event_counts_1m` from visible rows behind the watermark; for both rollups record intent in `rollup_dirty` before base changes, invalidate with visibility changes, and replace buckets (including empty ones) only if the read revision is current and all writes are settled. Bypass dirty aggregates or wait. Check. Two templates of one event type and two live versions remain visible, a skipped version gets a frontier, and eligible clean buckets equal the corresponding visible base query even after late writes, expiry, deletion and repair. The longer-than-source aggregate contract still requires qualification before rollout.
- [ ] **T2.5.4** (L, Sol) The durable fill job for a first spec or correction, not a version beginning at a commit (section 6). Serialize corrections to the same project/template in publication order. After the frontier settles, open a pending generation, pin target spec/policy and freeze eligible `rec_seq` membership and scrubbed source below it, requiring verified hosted provenance from `logs`/the durable manifest; exclude edge and unknown-origin rows, journal matches and logs already expired. Write day chunks under the pending generation via the SQL path or the worker path for specs with a `json` hole. Retry only after fencing and draining earlier attempts and settling cleanup; mark completion after settling writes and verifying exact output identities and multiplicity with accounted dispositions. Publish the generation, exact replacement membership and affected old/new rollup invalidations in one transaction. Check. Under late traffic, a kill mid-chunk, expiry before and after generation open and concurrent deletion, each eligible parsed identity has exactly one expected visible parse after cutover; unreplaced older and edge rows remain visible subject to live deletion, event expiry and privacy restrictions; edge rows with surviving body/args but no surviving event and unknown-origin rows are not selected, expired-after-open source membership is not reselected, and dirty-bucket reads agree with visible base rows or wait. Preserve manifests and reproducible sources through the backup chain, subject to section 6 retention/privacy qualification. For retroactive PII changes, fail closed for affected data rather than assume this ordinary hosted membership is sufficient (section 14, T10.7).

### E2.6 Web and evaluation

- [ ] **T2.6.1** (M, Opus) The templates page: counts, samples, first and last seen. Check. A browser test opens a template and sees its samples.
- [ ] **T2.6.2** (L, Opus) The spec editor with validation and an in-page test runner. Check. A user writes a spec by hand, publishes it, and sees typed events.
- [x] **T2.6.3** (L, Sol) The benchmark generator and the grouping scorer (section 17). It reads `CallSite` JSON, so it does not wait for the indexer. Check. `make eval-grouping` prints the four grouping metrics for Drain. [Bind #40](https://github.com/snowdamiz/bind/pull/40) · [measured reference baseline](../../evals/grouping/REPORT.md).
- [ ] **T2.6.4** (M, Sol) Brain from its paper behind the miner interface, and the miner comparison report (section 17). Check. `docs/gates/miner.md` gives both miners' scores over 5 shuffles and states which one ships.

## P3. Code intelligence

### E3.1 GitHub App (section 11)

- [ ] **T3.1.1** (Founder) Register the GitHub App with the four read permissions and the webhook secret.
- [x] **T3.1.2** (M, Sol) RS256 signing and verification in Mesh's `Crypto` (M24), and JWTs with it. Check. A token signed in Mesh verifies with a standard library, and the reverse. [Merged Bind #99](https://github.com/snowdamiz/bind/pull/99); [exact hosted Ubuntu toolchain regression](https://github.com/snowdamiz/bind/actions/runs/47514322987/job/145656345353) passed OpenSSL-to-Mesh and Mesh-to-OpenSSL with typed ordinary claims. Independent local PyJWT interoperability passed in both directions. This is ordinary synthetic JWT interoperability only, not live GitHub App integration or production authorization.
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

- [x] **T3.4.1** (M, Sol, **shared**) Migrations for `callsites`, `repo_snapshots`, `services` and `releases`. Check. Migration tests pass. Landed [#60](https://github.com/snowdamiz/bind/pull/60); [PostgreSQL 18.7 index migration qualification](https://github.com/snowdamiz/bind/actions/runs/46788773673/job/143145527190) and [current-tree rerun](https://github.com/snowdamiz/bind/actions/runs/47441136880/job/145418862340) passed apply, replay and rollback/reapply.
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
- [x] **T3.6.2** (M, Sol) Swift: the opt-in `OSLogStore` poller. Check. An iOS simulator test delivers `os.Logger` entries with format strings. [Merged bind-oss #14](https://github.com/snowdamiz/bind-oss/pull/14). Hosted iOS simulator delivered real os.Logger format strings through opt-in poller. [Acceptance evidence](https://github.com/snowdamiz/bind-oss/actions/runs/47356947637/job/145123898048).
- [x] **T3.6.3** (M, Sol) Swift: the `#log` macro product. Check. A record carries the source text of each interpolated expression. [Merged bind-oss #15](https://github.com/snowdamiz/bind-oss/pull/15). Actual compiled macro records written interpolation expressions; final iOS and Linux/macOS CI passed. [Acceptance evidence](https://github.com/snowdamiz/bind-oss/actions/runs/47405483023/job/145294781346).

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

- [x] **T5.1.1** (M, Sol) JSON Schema for the IR and `ItemSpec`. Check. The examples in section 7 validate. [Merged bind #79](https://github.com/snowdamiz/bind/pull/79). Hosted schema 90/90 including the actual section 7 examples. [Acceptance evidence](https://github.com/snowdamiz/bind/actions/runs/47308063920/job/144956040719).
- [ ] **T5.1.2** (L, Sol, one task per kind) Compile each of the ten query kinds, with ID-to-slot resolution, tenant predicates, pending-generation and exact superseded-membership predicates, live deletion and retention visibility, and clean-rollup selection as in section 6. Check. Golden SQL tests, and each compiled query runs on the demo dataset with visible identities and counts as expected.
- [ ] **T5.1.3** (M, Sol) Limits and the result cache keyed as in section 7, including registry snapshot, published replacement membership, deletion epoch and dirty-range revision, expiring by retention boundaries. Check. A second identical valid request is served from cache and says how old it is; deletion, expiry, cutover and a newly dirty closed bucket cannot serve stale results.

### E5.2 Logical SQL (section 9)

- [ ] **T5.2.1** (M, Sol) The ClickHouse read role, row policy and settings constraints. Check. The isolation test fails every attempt to read another project.
- [ ] **T5.2.2** (M, Sol) The view prelude and the `EXPLAIN AST` check. Check. A query that names a base table is rejected before it runs, and generated event/log views apply the exact generation, journal and retention visibility rules of section 6.
- [ ] **T5.2.3** (M, Sol) The isolation case generator, built from the `api` route table and the chat tool registry, and the SQL attack corpus with its nightly mutator (section 17). Check. A new route with no isolation case fails CI.

### E5.3 Primitives (section 7)

- [ ] **T5.3.1** (M, Opus) The ECharts wrapper with theme, formats, resize, labels, one rule for `setOption` merges on live updates, and the shared keyboard layer of section 7. Check. Visual snapshots in light and dark, a live update test that keeps zoom and series order, and a keyboard-only test that steps through the points of every chart type and opens a drill-down.
- [ ] **T5.3.2** (L, Opus, one task per primitive) Each display primitive with loading, empty, error, partial and stale states. Check. A story page and a visual snapshot per state.
- [ ] **T5.3.3** (M, Opus) The five control primitives and page-level filter application. Check. Changing the time range re-queries every item on the page.
- [ ] **T5.3.4** (M, Opus) The inspect drawer, drill-down links and annotations. Check. The drawer shows the IR, the SQL and ten rows for every primitive.

### E5.4 Dashboard store and builder (section 7)

- [x] **T5.4.1** (M, Sol, **shared**) Migrations for dashboards, revisions and the changelog. Check. Migration tests pass. [Merged bind #82](https://github.com/snowdamiz/bind/pull/82). Hosted dashboard revision/changelog migration and rollback/reapply passed. [Acceptance evidence](https://github.com/snowdamiz/bind/actions/runs/47342678361/job/145074296349).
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
- [ ] **T8.2** (L, Sol) The durable evaluator with batching, exclusive watermark horizons and the state machine (section 12). Check. Time-travel tests drive each rule type through all four states. A dirty or invalidated aggregate cannot produce a stale notification; if no valid result is available or recovery is paused, hold state without advancing the horizon. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T8.3** (M, Sol) Incidents, acknowledgement, silences and maintenance windows. Check. A silenced rule fires no notification and still records state.
- [ ] **T8.4** (M, Sol) Email, Slack and signed webhook channels as `notify.send` jobs on Mesh `Jobs`, filling the templates of T8.7 (section 12). Check. A retried evaluation enqueues one job, a retried send is delivered once to receivers that honor `webhook-id`, and the retry schedule matches section 12.
- [ ] **T8.5** (M, Opus) The alert pages, test firing and history. Check. A browser test creates a rule, test-fires it, and sees the incident.
- [ ] **T8.6** (S, Sol) The starter set and agent suggestions. Check. A new project has the two starter rules.
- [x] **T8.7** (S, Sol) Message templates for email and Slack: alert firing, alert resolved, drift finding, quota threshold, and ingestion stopped (sections 11 and 12). No template carries a log body. Check. Each template renders with fixture data and matches a stored snapshot. [Merged bind #81](https://github.com/snowdamiz/bind/pull/81). Compiled renderer and reference fixture snapshots pass for all five email/Slack message kinds; no log body. [Acceptance evidence](https://github.com/snowdamiz/bind/blob/46719310f08dfbef7e6def6c46fee435379578ab/templates/README.md).

## P9. Drift, edge mode and export

- [ ] **T9.1** (L, Sol) The drift analyzer on pull request events (section 11). Check. A pull request that changes a log statement in the demo repo produces a finding with the affected fields and items.
- [ ] **T9.2** (M, Opus and Sol) The drift inbox and notifications. Check. The finding appears in the web app and in Slack.
- [ ] **T9.3** (M, Sol) Pre-computed specs that activate when the commit lands. Check. The first record from the new release parses with the new spec.
- [ ] **T9.4** (L, Sol) The CLI: `login`, `pull`, `push`, `test`, `drift`, `suggest`, `doctor`, `tail`. Check. Each command has an end-to-end test against staging, and `bind drift` returns the documented exit codes.
- [ ] **T9.5** (L, Sol) Logging rewrite suggestions as diffs. Check. `bind suggest --apply` produces a patch that compiles in the demo repo.
- [ ] **T9.6** (M, Sol) Signed bundles from `GET /v1/config`: an Ed25519 online key that lasts 90 days, signed by one of two offline root keys that the SDKs pin (section 5). Check. A tampered bundle is rejected by both SDKs, and a bundle signed by a rotated online key is accepted without an SDK update.
- [ ] **T9.7** (L, Sol) Edge mode in the Node SDK. Check. With strict mode on, a packet capture shows no body text leaving the process.
- [ ] **T9.8** (L, Sol) The Swift runtime and edge mode in the Swift SDK. Check. The golden vectors pass on iOS and Linux, and the fuzzer includes Swift.
- [ ] **T9.9** (M, Sol) Gateway and loader handling of edge-parsed records: scrub `edge.fields`, turn inner tokens into final tags, validate field types, apply PII transforms to fields that hold no token, and write `edge` 1 on the event and verified edge provenance in `logs.parse_origin` and the manifest regardless of retained body or args (sections 5 and 14). Check. A record with a wrong field type is rejected and counted, a raw email in an edge field is masked before the R2 write, and the same address sent through edge mode and through the hosted path gets one tag. Both strict and non-strict edge records are excluded from hosted backfill even when an event is missing or expired; restore and replay preserve provenance and unknown provenance never defaults to hosted.

## P10. Commercial surface (section 13)

- [ ] **T10.1** (M, Sol) The durable usage pipeline from the loader's `usage_ledger` to `usage_hourly` to Stripe meter events, closing hours using the exclusive watermark and reconciling with eligible clean rollups over matching scopes (section 13). Check. A month of synthetic usage produces the expected invoice, a skipped duplicate or dropped record is not billed, and a replay or restore adds nothing to the original ledger charge. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T10.2** (Founder) Open and verify Stripe, and register for sales tax.
- [ ] **T10.3** (L, Sol and Opus) Stripe products, checkout, the customer portal, webhooks, failed-payment handling and tax. Check. Test-mode runs cover upgrade, downgrade, failure and recovery.
- [ ] **T10.4** (M, Sol and Opus) Quotas, soft and hard caps, spend alerts and the fair-use cap on AI use. Opus builds the in-app banner. Check. A project at its hard cap gets 429 at the gateway and a banner in the app. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T10.5** (L, Sol) Teams, roles, the permission table and API tokens. Check. A test per role and route. Its laws in section 17 verify, and its `meshc test` tests pass.
- [ ] **T10.6** (L, Opus) Settings pages for projects and organizations. Check. Each setting changes behavior in an end-to-end test.
- [ ] **T10.7** (L, Sol) Retention enforcement and deletion (sections 6 and 14): pinned retention, durably recoverable and completeness-checked deletion journal and privacy restrictions, stable deletion journal matches, atomic deletion epoch and rollup invalidations, live visibility on every read including cached results, and durable lightweight-delete and monthly physical cleanup jobs for project and person deletions. Fence physical cleanup and run the second pass only after previously admitted affected writes settle and unfinished work cannot admit matching rows. Include retained preparation and frozen sources, chat results and archives in cleanup; preserve journal and required recovery metadata. Check. Deleted rows vanish from all reads and cached results at commit, in-flight units and generations, segment replay and restore cannot bring them back, and physical removal meets the section 14 deadlines. Expiry and deletion cannot leave an eligible clean rollup inconsistent with visible base rows. Qualify longer-than-source aggregate deletion and retained-source disposal before rollout. Test primary loss/rollback after a deletion acknowledgement or visibility restriction; recover the exact current journal/epoch/revisions or freeze even cached reads if completeness is unknown. Historical PII scope, remedy and deadlines remain a founder decision (section 14); qualify interim withholding across pinned units, frozen/expired sources, older and edge events, archives, cached and derived outputs and restore. Do not treat an ordinary backfill as comprehensive PII remediation. Verify any approved repair under a distinct manifest identity with authorized dispositions before lifting the restriction.
- [ ] **T10.8** (L, Opus and Sol) The admin console. Check. It shows margin per project and can stop a project's ingest and model calls.

## P11. Hardening (sections 14, 15, 17, 19)

- [ ] **T11.1** (L, Sol) The production footprint in OpenTofu: two ClickHouse replicas, three Keeper nodes, a Postgres replica. Qualify the metadata durability and completeness mechanism (sections 6, 15 and 17), not merely synchronous-mode configuration. Check. Fault each single host, including primary loss with the standby available and unavailable, and verify exact eligible accepted membership and original charges after supported recovery. Demonstrate that unsafe commits/promotions are prevented or lost committed registrations, persistent owners, attempts, finish/ledger, deletion and visibility state are detected and exactly recovered against independent evidence. With deliberately missing evidence, no affected acknowledgement, read, write, watermark advance, billing or retirement is permitted until completeness is established. A fail-closed freeze is not a passing no-loss recovery; record the supported failure envelope and downtime before claiming the durability target.
- [ ] **T11.2** (M, Sol) Scheduled backups and an automated monthly restore drill on durable Mesh `Jobs` (sections 6 and 15). Check. Restore into a scratch target with a fresh incarnation and fence and drain old writes, retain original ordinals, owners, manifests, pins, ledger and watermark floor, replay from the cut, reconcile newer published and pending generations including expired-after-open sources, and apply the current deletion journal and retention. Verify exact visible identity membership and multiplicity and invalidate affected caches and both rollups, including restored-only buckets, before reopening. Apply pending privacy restrictions before exposing restored data. Qualify recovery after an older Postgres image as well as an older ClickHouse target, including absent registrations, retired-source owners, and missing deletion/visibility commits. Verify current metadata against an independent completeness boundary, not just intact references; missing or unverified evidence keeps the affected target frozen.
- [ ] **T11.3** (M, Sol) Metrics, dashboards, paging, the canary in production, and the status page. Check. Each page-worthy alert in section 15 fires in a game day.
- [ ] **T11.4** (L, Sol) Load tests against every design target in section 6. Check. `docs/gates/load.md` shows each target met.
- [ ] **T11.5** (L, Sol) Failure tests: ClickHouse down, R2 down, a poisoned segment, a crashed loader, a full disk, degraded Postgres primary loss and missing committed recovery metadata (section 17, T11.1). Check. Each test's expected behavior is observed and recorded.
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
