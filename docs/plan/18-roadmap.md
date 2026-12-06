# 18. Roadmap from first commit to public launch and beyond

This section orders the work into thirteen phases. Every phase ends in something a person can use. Section 21 breaks each phase into tasks.

Agents work on this around the clock (D8), so the roadmap gives no dates. It gives order, dependencies, size, and the few steps that agents cannot speed up.

## How to read sizes

Size is the count of verified pull requests a phase needs, not time.

| Size | Pull requests |
| --- | --- |
| S | Up to 3 |
| M | 4 to 10 |
| L | 11 to 25 |
| XL | 26 to 60 |

## Phases

| Phase | Name | Size | Depends on | What ships at the end |
| --- | --- | --- | --- | --- |
| P0 | Foundations and Mesh gates | L | Nothing | `make dev` starts every process locally. A gate report says whether Mesh meets the gateway and loader targets. |
| P1 | Ingest to log viewer | XL | P0 | A hosted log viewer. Sign in, create a project, send logs from Node, Swift or OTLP, search and tail them. |
| P2 | Templates without a model | L | P1 | Logs grouped by template. Hand-written parser specs produce typed events, with backfill. |
| P3 | Code intelligence | XL | P2 | The read-only GitHub App. Every template links to its source line. Shapes are known before the first log arrives. |
| P4 | Structuring agent | L | P3 | New log shapes become named, typed events with no human step. The review queue works. |
| P5 | Query layer and primitives | XL | P2 | Hand-built dashboards. Every primitive in section 7 renders from a spec, with the inspect drawer, revisions and revert. |
| P6 | Dashboard agent | L | P4, P5 | A new project's dashboard builds itself, evolves, and respects user edits. |
| P7 | Chat agent | L | P5 | Chat answers from executed queries and can save results to a dashboard. |
| P8 | Alerts | M | P5 | Alert rules, incidents, three notification channels, chart annotations. |
| P9 | Drift, edge mode and export | L | P4 | The drift inbox and `bind drift`. Logging rewrite suggestions. Client-side parsing and redaction in both SDKs. `bind pull`, `push` and `test`. |
| P10 | Commercial surface | L | P1 | Stripe billing on the ingest meter, quotas, teams and roles, settings, retention and deletion, the admin console. |
| P11 | Hardening | XL | P1 onward, finishes after P10 | The full high-availability footprint, tested backups, load and failure tests passed, a penetration test, the security page, the docs site. |
| P12 | Public launch | M | All of the above | Open sign-up with pricing live. |

## Dependency graph

```mermaid
flowchart LR
  P0["P0 Foundations"] --> P1["P1 Ingest to log viewer"]
  P1 --> P2["P2 Templates"]
  P2 --> P3["P3 Code intelligence"]
  P3 --> P4["P4 Structuring agent"]
  P2 --> P5["P5 Query and primitives"]
  P4 --> P6["P6 Dashboard agent"]
  P5 --> P6
  P5 --> P7["P7 Chat agent"]
  P5 --> P8["P8 Alerts"]
  P4 --> P9["P9 Drift, edge, export"]
  P1 --> P10["P10 Commercial surface"]
  P1 --> P11["P11 Hardening"]
  P10 --> P11
  P6 --> P12["P12 Public launch"]
  P7 --> P12
  P8 --> P12
  P9 --> P12
  P11 --> P12
```

The critical path is P0, P1, P2, P3, P4, P6, P12. P5 runs beside P3 and P4. P10 and most of P11 run beside everything after P1.

## Execution: as parallel as the dependency graph allows

The work is run by a coordinator that hands tasks to subagents (D18). The objective is completed, verified work on the default branches, not the number of changes started. Parallelize within real dependencies, available verification capacity, and the integration queue below.

### Rules for the coordinator

1. **Start eligible work as capacity permits.** A task does not wait for its phase, epic or an unrelated neighbor. A phase is a set of dependencies, not a gate. P5 can start when the `events` table and registry exist; integration capacity determines how much is published at once.
2. **One subagent, one task, one worktree.** No two subagents share a checkout or a branch.
3. **Fan out wherever a task says so.** "One task per kind", "per primitive" and "per tool" in section 21 mean one subagent each. The ten query kinds, the eighteen primitives and the ten chat tools are each built in parallel.
4. **Split by seam, not by size.** A task tagged with two models in section 21 runs as two subagents at once, one on each side of the directory boundary, against the interface the plan already fixes.
5. **Build against the contract before the other side exists.** Sections 5, 6 and 7 fix the data shapes. A web task starts against a stub of the API it needs, and an SDK task starts against a fake gateway. Neither waits for the real service.
6. **Finish before starting more.** Before starting each work unit, name its finite acceptance check, declared merge scope, real dependencies, and terminal stop conditions (pass, failure with a handoff, or a named hold). Finishing, fixing findings, reviewing, qualifying, publishing, and merging are progress. Repeated status reports or deeper unpublished branches are not. Run the checks and independent review promptly; another task starts only if integration capacity remains.
7. **Stop unproductive loops.** Repeat a gate only on new evidence or a changed relevant root. Add a proof stage only for new evidence or a necessary dependency. Retry an infrastructure failure only against evidence of recovery of the failed prerequisite. Keep the two-failure restart and fresh independent review rules unchanged.
8. **Replace, do not wait.** A subagent that makes no observable progress for its task's size is stopped and replaced by a fresh one with the full brief.

### Integration queue and standing merge authority

The founder's instruction of 2026-12-01 authorizes the coordinator to merge when necessary. Apply this to `bind`, `bind-oss`, and the `mesh-lang` changes needed by Bind.

- **Default limit: 10 open in-plan PRs across the three repositories**, including drafts, dependency layers and automated D19 gitlink bumps. Reserve one of the ten slots for the D19 hourly bump even when no bump is currently open. Count the existing inventory before publishing; work on existing PRs is allowed above the limit. Keep unstarted work in section 21 and unpublished work on a branch or in an isolated stage with a reproducible handoff, not a speculative PR. One task still means one reviewable PR unless the task explicitly splits.
- **Drain first.** When at or above the limit, do not open another task PR. Prioritize merge-ready roots, review fixes, qualifying blockers, then their dependents. Only an explicitly requested governance change or an indispensable blocker that unlocks the existing queue may exceed the limit; record the reason in the PR. D19 keeps checking hourly and may create its one required candidate above the cap while an inherited backlog is being drained; record that as a D19 exception, reuse the active candidate rather than accumulating multiple bump PRs, and keep the full qualification and fix-forward rules unchanged. Return below the limit before resuming ordinary publication. Retire only demonstrably obsolete or superseded PRs, linking the replacement or preserved source; never hide an unresolved task or delete its history merely to reduce the count.
- **Publish as soon as ready.** When an independently useful merge scope has exact-source independent review (where required) and ordinary pre-PR qualification, publish its PR against current main or its real dependency base, subject to the queue and CI rules above. Run all required checks on the actual PR event. Do not start another speculative descendant because the predecessor cannot merge. If publication is blocked, push the finished, independently reviewable source to a topic branch when appropriate for review or CI, and preserve a reproducible handoff.
- **Merge as soon as ready.** The coordinator has standing founder approval for ordinary in-plan merges, including necessary protected-path and upstream Mesh implementation changes, after the independent review required by the existing model rules, applicable qualification for the exact candidate and relevant base, and all required repository checks pass. Use normal PR merge permissions, in dependency order, without force-pushes to default branches, administrator bypass, suppressing checks, or weakening gates. Retarget proven descendants after a parent merges, re-review material changes and requalify where the base or candidate changes the evidence.
- **Separate merge readiness from task completion.** A self-contained source or fixture PR may land if its declared merge scope is fully qualified and the remaining task acceptance genuinely depends on a later integration or founder-controlled live step; document that pending gate and keep the task unchecked. A failed, canceled, missing, or stale applicable qualification is not a pass. When CI is unavailable, stop publishing ordinary new PRs, preserve work and evidence, and resume checks when service is restored. Do not repeatedly restart jobs that cannot start.
- **Keep holds local.** If a scope cannot land, record the exact blocking evidence, the owner, and the observable release condition. Resolve that blocker or start another eligible root within capacity. Do not hold unrelated work behind a D19 candidate, a founder-only step, stale base, or another task's failed gate.
- **Keep the founder boundary.** Standing merge approval is not authorization for policy decisions, changes to security or acceptance requirements, branch-protection exceptions, license/advisory waivers, purchases, production secrets, cloud provisioning, live deployment, public release, or other founder-only operations. Request separate approval for those actions and for work outside the plan. The independent review and protected merge rules remain in force; this instruction replaces repeated per-PR founder confirmation for eligible merges, not required checks or repository permissions.

### Check the next delivery decision

Before dispatch, publication, merge, or a retry, check the active decision with [delivery_guard.py](tools/delivery_guard.py). Save the JSON snapshot with the task handoff and update it from actual source, review, PR, and gate receipts. Include the queue inventory across all three repositories, all active units and eligible roots under consideration, real dependency edges, and prior attempts. A stack base must have a necessary dependency edge.

```sh
python3 -B docs/plan/tools/delivery_guard.py snapshot.json
python3 -B docs/plan/tools/delivery_guard.py --phase-graph
python3 -B -m unittest discover -s docs/plan/tools
```

The [test fixtures](tools/test_delivery_guard.py) show the input format. The guard checks the proposed decision against the supplied facts offline. It does not fetch evidence, run qualification, approve merges, or change the queue, PRs, or repository checks. A passing decision is not a gate receipt; unknown evidence is not a pass.

### What limits the width

| Limit | Why it exists | How the plan keeps it small |
| --- | --- | --- |
| Integration capacity | Open PRs consume verification and review capacity | Apply the 10-PR default and drain-first rules above; document narrow exceptions. |
| Shared files | Two changes to one file cannot both land first | Only three exist: the `RawRecord` definition and the two schema directories. Each migration and each DDL change is its own new file with a timestamp in its name, so two tasks never edit the same file. Only a change to an existing table's definition takes the **shared** lock. |
| Real dependencies | A backfill needs the registry | The dependency graph above, and "Depends on" in each section's build units |
| Founder steps | Accounts, secrets, production approvals | Listed below. The coordinator asks for all of them on day one and never blocks other work on one. |
| Wall-clock steps | A 14-day keep rate cannot be hurried | Listed below. Started as early as their inputs allow. |
| The Mesh version | Every Mesh task builds against the commit that `vendor/mesh` records | `vendor/mesh` follows the newest upstream `main`, and the hourly bump job moves it (D19). A Mesh fix reaches every task with the next bump. Tasks keep running while a bump is tested. |

### Which model does what

Two model roles build the product (D18). The visual role uses Opus when Claude quota is available and Neon when Claude usage is exhausted.

| Work | Model and setting | Covers |
| --- | --- | --- |
| Design and visual work: anything a person sees or interacts with | Claude Opus 5.5, effort `xhigh`; quota fallback: Gemini 4 Neon, thought level `xhigh` | `web/`, the admin console, and the layout and visual design of the docs site, the pricing page and the security page |
| Everything else | GPT-6.2 Sol, reasoning effort `xhigh` | `services/`, `lib/`, Mesh migrations, the Mesh gates, every fix in `vendor/mesh`, `bind-oss` (SDKs, CLI, spec, TypeScript and Swift runtimes), `infra/`, ClickHouse DDL and roles, `evals/`, benchmarks, runbooks, docs text, and the message templates for email and Slack in `templates/` |

- **The directory decides.** A task's model follows from where its code lives. Section 21 tags every task, so no subagent has to judge it. The `Opus` tag includes its Neon fallback.
- **Visual work splits off.** A Mesh service that serves a page is Sol's work. The page is Opus's work. They are two pull requests.
- **Message text goes to Sol.** Emails, Slack messages, webhook payload text and CLI output are written by Sol. Email and Slack messages are template files in `templates/`. Text inside a screen, such as a label or an empty state, is written by Opus with the screen, because it lives in the component.
- **Review follows the same split.** A fresh Opus subagent (or Neon during Claude quota exhaustion) reviews each visual pull request, and a fresh Sol subagent reviews every other pull request. The subagent that wrote a change never reviews it. A task tagged with both models is two pull requests, and each gets its own model's review.
- **Claude quota fallback.** When Claude usage is exhausted, explicitly select Gemini 4 Neon at `xhigh` for visual builds, retries, and fresh independent visual reviews. Preserve a quota-paused child's source and handoff, then stop it before starting its replacement. Record the actual model and reason. Resume Opus for new visual assignments when Claude quota is available again. If Neon at `xhigh` is unavailable, record a local hold. Never move visual work to Sol or relax ownership, independent review, or acceptance checks.
- **A task that fails twice restarts fresh.** It goes to a new subagent of the same model with the full brief and the notes from both failures, subject to the quota fallback above. Record the restart on the task. Briefs name only the sections a task needs, which every section being its own file makes possible. The coordinator watches each model's failure rate from the first day.

In Acid, these are the `delegate_task` targets on the machine the plan was written on. Provider instance IDs differ per machine, so the coordinator reads them from `orchestrator_capabilities`.

| Model | Target |
| --- | --- |
| GPT-6.2 Sol | An enabled Codex instance, model `gpt-6.2-sol`, `reasoningEffort=xhigh` |
| Claude Opus 5.5 | An enabled `claudeAgent` instance, model `claude-opus-5-5`, `effort=xhigh` |
| Gemini 4 Neon (visual quota fallback) | An enabled `antigravity` instance, model `gemini-4-neon`, `thought_level=xhigh` |

Pass the settings in `target.options` and check the model and options returned by Acid.

### Tracks

Each track owns its directories, so two subagents never edit the same files. A track is an ownership boundary, not a queue. Many subagents work inside one track at once.

| Track | Phases | Owns | Mostly built by |
| --- | --- | --- | --- |
| Structuring | P2, P3, P4, P9 | `services/loader`, `lib/registry`, `lib/llm`, worker jobs for indexing and structuring | Sol |
| Query and web | P5, P6, P7, P8 | `lib/query`, `web/`, worker jobs for dashboards and alerts, chat in `services/api` | Sol for `lib/` and `services/`, Opus for `web/` |
| Commercial | P10 | Accounts, billing, settings and admin in `services/api` and `web/` | Sol for `services/`, Opus for `web/` |
| SDKs | P1, P3, P9 | `bind-oss` | Sol |
| Mesh | Continuous | `vendor/mesh`, upstream pull requests, and every Mesh addition Bind needs (D21) | Sol |
| Infrastructure | P0, P11 | `infra/`, runbooks, monitoring | Sol |
| Evaluation | P2 onward | `evals/`, benchmark corpora, CI gates | Sol |

### How wide each phase can run

These are the largest sets of tasks in section 21 that have no dependency on each other inside a phase. The real width is larger, because phases overlap.

| Phase | Tasks that can run at once |
| --- | --- |
| P0 | The repos, the staging infrastructure code and the storage spike on day one. Once the toolchain image exists, the compression gate, and then the other seven Mesh gates together, since three of them decode gzip. The Mesh additions that P1 and P3 need start on day one too. |
| P1 | gzip, zstd and protobuf in Mesh, the gateway endpoints, the loader model and simulator, accounts, the Node SDK, the Swift SDK, the web shell and the demo apps. Eight streams. |
| P2 | The spec schema and vectors, three runtimes, the matcher, the miner, the registry and the benchmark generator |
| P3 | The GitHub App, repo fetch, the four grammars and their skeleton rules per language, and SDK capture |
| P5 | Ten query kinds, eighteen primitives, the dashboard store and the builder. Over thirty subagents. |
| P6 to P10 | Five phases at once after P5, each with five to ten independent tasks |
| P11 | Infrastructure, backups, monitoring, load tests, failure tests, docs and runbooks |

## Launch stages

The stages are decision D15. Each has entry criteria and exit tests. Section 17 defines the measurements and section 19 has the checklists.

| Stage | Starts when | Who | Ends when |
| --- | --- | --- | --- |
| Design partners | P4 is done | Three to five teams the founder picks. At least two Node backends and two Swift apps. | P6 and P7 are in partners' hands, structuring metrics meet their targets on partner repos, and partners keep most agent-built items after 14 days. |
| Private beta | P6 to P10 are done and the P11 backup and isolation tests pass | A waitlist, admitted in batches | Load and failure tests pass, the penetration test findings are closed, billing has charged real invoices correctly, and the beta has run two weeks without a data-loss incident. |
| Public launch | P11 and the beta exit tests are done | Anyone | Ongoing |

Partners start before dashboards exist on purpose. Their repos and logs are the evaluation set for the structuring agent, and the dashboard agent is tuned on their data as P6 lands.

## The Mesh track

Bind dogfoods Mesh (D2b), so every item here is fixed in Mesh, improvements included. M1 to M16 are gaps found in the source review (`.audit/research/mesh-lang.md`). M17 to M20 are gaps that Bind's own code found. M21 to M32 replace the Rust packages and the Envoy proxy that an earlier version of this plan used (D21). M33 comes from moving notifications onto `Jobs` (D22). Agents add a row whenever they find another gap. "Workaround" is what the plan does until the fix lands. A phase never waits on an item marked as an improvement.

| ID | Mesh change | Needed by | Kind | Workaround until then |
| --- | --- | --- | --- | --- |
| M1 | Follow the newest `main`: vendor it as a submodule, move it with an hourly bump job, and build the toolchain reproducibly in CI for Linux x86_64 (D19) | P0 | Blocker | None |
| M2 | Configurable HTTP request body limit, per route | P3 | Blocker | SDK batches stay under 256 KiB compressed, inside today's 1 MiB cap. The GitHub webhook route needs 25 MB (section 11). |
| M3 | HTTP/1.1 keep-alive in the server | P11 | Blocker | Every request from Cloudflare opens a new TLS connection, which staging traffic tolerates. |
| M4 | Non-blocking socket I/O in the HTTP server | P11 | Improvement | The admission limit (M29) caps concurrency per node below the worker count. |
| M5 | Streamed HTTP responses | P7 | Improvement | Chat and live tail use WebSocket. |
| M6 | HTTP client: total timeout above 120 seconds, an error channel for stream callbacks | P4 | Improvement | Model calls are sized to finish well inside 120 seconds. Slow endpoints are excluded from the allow list. |
| M7 | Regex without the process-wide mutex and the 64-pattern cache limit | P1 | Improvement | The scrubber's detectors and the parser runtime are hand-written lexers and use no regex (section 14). |
| M8 | File append and writes past 16 MiB | P3 | Blocker | None. The repo unpack writes files of any size (section 11). |
| M9 | Public `LISTEN` and `NOTIFY` in the Postgres driver | P2 | Improvement | The loader polls the registry snapshot version. |
| M10 | A metrics API and exporter | P1 | Blocker for P11 | A hand-written `/metrics` handler with counters held in an actor. |
| M11 | A subprocess API | P3 | Improvement | None needed. If the SwiftSyntax fallback of section 4 triggers, M11 is built first. |
| M12 | `BytesBuilder` beyond 64 KiB | P1 | Improvement | Large bodies are built with `Bytes.concat`. |
| M13 | Soak test and fixes for durable `Jobs` | P2 | Blocker | None. Backfills in P2, and every agent after it, run on durable jobs. The soak itself runs in P0. |
| M14 | `meshc test --coverage` | P11 | Improvement | Coverage is not measured for Mesh code. Behavior tests and end-to-end tests carry the proof. |
| M15 | WebSocket binary frames and a verified `Ws.serve_tls` | P7 | Blocker | Text frames only. No workaround for TLS, which must end in the Mesh process. |
| M16 | A per-job handler timeout above the 60-second default, verified on the newest `main` | P4 | Blocker | Landed upstream as `timeout_ms` per job. The Jobs soak (T0.3.7) verifies it. One model call can take 74 seconds at P90 and cannot be split, so a 60-second limit would kill and repeat it. |
| M17 | Laws over `String` and `Bytes`, and every other form a Bind law needs that `meshc verify` reports as unsupported (D20) | P2 | Improvement | The law waits in `laws-pending/` and its `meshc test` regression test runs (section 17). |
| M18 | Garbage collection of by-value sum types. Under `MESH_GC_STRESS=1`, a nested sum stores a live string pointer at an offset the collector skips (`lib/parser/README.md`). | P2 | Blocker | None. Upstream merged an alignment fix in pull request #46 on 2026-11-27, after the commit `vendor/mesh` records today. The first bump takes it, and the parser and loader checks run again on it. |
| M19 | Builds at `--opt-level 2` on macOS fail or abort on several parser suites (`lib/parser/README.md`) | P2 | Improvement | Local checks run at `--opt-level 0`. |
| M20 | A consumer of `bind-parser` must import `JsonValue` from `RecordJson` by hand, or the compiler cannot lay out the JSON variant in a field result (`lib/parser/README.md`) | P2 | Improvement | The consumer's entry module imports it. |
| M21 | gzip and zstd, with streaming decode and a size limit that refuses a decompression bomb | P0 | Blocker | None. The gateway gate decodes gzip posts. |
| M22 | Protobuf decoding, enough for OTLP logs | P1 | Blocker | None. |
| M23 | A tree-sitter module, with grammar packages for TypeScript, TSX, JavaScript and Swift in `mesh-lang` | P3 | Blocker | None. |
| M24 | RSA PKCS#1 v1.5 signing and verification (RS256) in `Crypto` | P3 | Blocker | None. The GitHub App JWT needs it. |
| M25 | A streaming tar reader that rejects absolute paths, `..` segments and links that leave the root | P3 | Blocker | None. |
| M26 | Compiler and runtime speed for byte and string scanning, driven by the loader gate | P1 | Blocker only if the loader gate fails | The loader runs at the speed it reaches, on more cores. |
| M27 | Client certificate checks in `HTTP.serve_tls`, for Cloudflare's Authenticated Origin Pulls | P11 | Improvement | The host firewall admits only Cloudflare's address ranges on 443. |
| M28 | HTTP/2 through ALPN and gRPC in the HTTP server, for OTLP `LogsService/Export` | P1 | Improvement | OTLP/gRPC is not offered. Exporters use OTLP over HTTP. |
| M29 | An admission limit: a concurrency cap per listener that answers 503 with `Retry-After` before the accept queue fills | P1 | Improvement | `gateway` counts its requests in flight in an actor and answers 503 above 400. |
| M30 | Two instances sharing one port during a deploy, through `SO_REUSEPORT` or systemd socket activation | P1 | Improvement | A deploy drains the host from Cloudflare's load balancer first (section 15). |
| M31 | WebSocket upgrades on the HTTP server's own port | P7 | Improvement | The WebSocket server keeps its own port, which Cloudflare reaches through its own hostname. |
| M32 | Multi-host Postgres URLs with `target_session_attrs=read-write`, so the pool follows the leader | P11 | Improvement | Failover is a runbook that changes the URL and restarts the units (section 15). |
| M33 | Per-key rate limits in `Jobs`, so jobs that share a key, such as one Slack channel, run at most once per interval | P8 | Improvement | The `notify` handler snoozes on 429 with the `Retry-After` delay (section 12). |

Rules for the track. Bind dogfoods Mesh, so a broken language gets fixed, not routed around.

1. An agent that hits a Mesh defect fixes it as part of its task. It writes a minimal reproduction in `vendor/mesh` first, then the fix with a Mesh test, and laws where the fix touches pure code.
2. The fix is a pull request to `mesh-lang`. The coordinator merges independently reviewed and qualified in-plan changes under the founder’s standing authority, following the integration queue above.
3. Until the fix merges, the task's branch may point `vendor/mesh` at the fix commit, rebased on the newest `main`. Once it merges, the next bump returns `vendor/mesh` to `main`.
4. A workaround ships first only when the fix is too large for the task. The fix then becomes its own Mesh track task that starts at once, and the workaround is deleted when the fix lands.
5. `vendor/mesh` follows the newest `main` (D19). A bump that breaks Bind becomes the top Mesh track task and is fixed forward, in Mesh when Mesh is wrong and in Bind when Bind is wrong. Until then, Bind stays on the last commit that passed, and no other work waits for it. Bind never stays on an old commit to avoid a fix.

## The fallback if a Mesh gate fails

P0 measures two things (A6).

| Gate | Target | If it fails |
| --- | --- | --- |
| `gateway` on the Mesh HTTP server | 2,000 requests per second per node with P99 under 250 ms before the R2 write and no 503. A second run holds requests as grouped acknowledgement does and reports the highest rate with no refusal. Section 6 expects about 1,300 for that run. | Fix the HTTP server first (M3, M4) and measure again. Between 500 and 2,000 requests per second, add nodes, because `gateway` holds no state. Below 500, the HTTP server gets more runtime work in Mesh until it reaches the target. D21 rules out moving the accept path out of Mesh. |
| `loader` match and extract | 50,000 lines per second per core | Profile the kernel and fix the Mesh compiler and runtime where the time goes (M26). Until it reaches the target, the loader runs on more cores. |

Neither fallback changes any other component, because `gateway` and the loader kernel sit behind the interfaces in section 6. Neither changes the backend language, which D2b rules out.

## Steps only the founder can do

| Step | Needed by |
| --- | --- |
| Order OVHcloud US servers and choose the install fee or the 12-month commitment | P0 for staging, P11 for the full footprint |
| Create the Cloudflare account, the domain, and the R2 buckets in the `us` jurisdiction | P0 |
| Open the OpenRouter Business plan and set the account privacy and guardrail settings | P4 |
| Register the GitHub App and its webhook secret | P3 |
| Open and verify the Stripe account, register for sales tax | P10 |
| Hold production secrets and approve production deploys | P1 onward |
| Decide upstream changes outside the standing in-plan merge authority | As needed |
| Recruit design partners and run their feedback sessions | Before P4 ends |
| Approve the terms of service, the privacy policy and the data processing agreement | P11 |
| Choose and book the penetration test | P11 |
| Approve pricing and the launch date | P12 |

## Steps bound by wall-clock time

| Step | Why agents cannot shorten it |
| --- | --- |
| Server delivery | The research found no published OVHcloud delivery time (`.audit/research/us-hosting.md`). Order early. |
| The 14-day keep rate | The dashboard agent's main quality metric needs items to be at least 14 days old. |
| Partner Swift data | A partner's iOS app sends logs only after its next App Store release includes the SDK. Node partners produce data on their next deploy. |
| The two-week beta soak | Its purpose is elapsed time under real traffic. |
| The penetration test | Booked with an outside firm. |
| Stripe and tax registration | Verification by third parties. |
| A SOC 2 audit, when a customer asks | A Type II report needs an observation window of months (D14). |

## After public launch

Ordered by expected demand. Each is a phase of its own with the same rules.

1. Python SDK and call-site analysis. An existing open-source extractor already covers Python (`.audit/research/prior-art-and-benchmarks.md`).
2. Browser capture in the Node SDK's sibling package.
3. An MCP server, so a developer's own coding agent can query Bind and apply logging suggestions.
4. SSO and SCIM.
5. SOC 2, when the first customer asks.
6. Kotlin and Android, then Go.
7. A second region in the EU.
8. Per-item rollups for heavy dashboards, and a self-serve long-retention archive.
