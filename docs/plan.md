# Bind implementation plan

Bind is an agent-run logging and analytics service. Developers send unstructured logs through a thin SDK or an OpenTelemetry endpoint and install a read-only GitHub App. An agent uses the source code to turn log lines into typed events, a second agent builds the project's dashboards from a blank slate, and a chat agent answers questions from executed queries.

This plan takes Bind from an empty repository to a public, billed, multi-tenant service. "Bind" is a working name.

## Resume implementation

The original November 27 implementation was preserved on
[`t3/9a17ab18`](https://github.com/snowdamiz/bind/tree/t3/9a17ab18), with
integrated checkpoint `6459afa605a0cd822415079fd8a4e872e797e668`. The
[historical handoff](plan/handoff-2026-11-27.md), its
[branch inventory](plan/handoff-branches-2026-11-27.tsv), and the
[December 1 recovery map](plan/recovery-2026-12-01.md) identify the
implementation and evidence that can be reused. This plan's latest
decisions take precedence over that historical branch; recover task-sized
changes onto current `main`, not a wholesale merge of obsolete architecture.

## How to read this plan

Section 1 is on this page. Every other section is its own file, so an agent can load only what its task needs. Section 0 is an added plain-language summary of sections 4, 6, 8, 10 and 12.

| # | Section | File |
| --- | --- | --- |
| 0 | How the main loop works, in plain terms | [plan/00-main-loop.md](plan/00-main-loop.md) |
| 1 | Decisions log | This page |
| 2 | Architecture overview | [plan/02-architecture.md](plan/02-architecture.md) |
| 3 | Tech stack | [plan/03-tech-stack.md](plan/03-tech-stack.md) |
| 4 | Code analysis scope and roadmap | [plan/04-code-analysis.md](plan/04-code-analysis.md) |
| 5 | The parser artifact | [plan/05-parser-artifact.md](plan/05-parser-artifact.md) |
| 6 | Ingest and storage pipeline | [plan/06-ingest-storage.md](plan/06-ingest-storage.md) |
| 7 | Dashboard primitive library | [plan/07-dashboard-primitives.md](plan/07-dashboard-primitives.md) |
| 8 | Dashboard agent design | [plan/08-dashboard-agent.md](plan/08-dashboard-agent.md) |
| 9 | Chat agent design | [plan/09-chat-agent.md](plan/09-chat-agent.md) |
| 10 | Structuring agent design | [plan/10-structuring-agent.md](plan/10-structuring-agent.md) |
| 11 | GitHub App | [plan/11-github-app.md](plan/11-github-app.md) |
| 12 | Alerts and notifications | [plan/12-alerts.md](plan/12-alerts.md) |
| 13 | Product surface | [plan/13-product-surface.md](plan/13-product-surface.md) |
| 14 | Privacy, security and compliance | [plan/14-privacy-security-compliance.md](plan/14-privacy-security-compliance.md) |
| 15 | Reliability and operations | [plan/15-reliability-operations.md](plan/15-reliability-operations.md) |
| 16 | Cost model and pricing | [plan/16-cost-model-pricing.md](plan/16-cost-model-pricing.md), computed by [plan/cost-model.mjs](plan/cost-model.mjs) |
| 17 | Testing and evaluation | [plan/17-testing-evaluation.md](plan/17-testing-evaluation.md) |
| 18 | Roadmap | [plan/18-roadmap.md](plan/18-roadmap.md) |
| 19 | Documentation, developer experience and launch checklist | [plan/19-docs-dx-gtm.md](plan/19-docs-dx-gtm.md) |
| 20 | Risks and mitigations | [plan/20-risks.md](plan/20-risks.md) |
| 21 | Task breakdown and the first two weeks | [plan/21-task-breakdown.md](plan/21-task-breakdown.md) |

Read section 0 first. It explains in plain terms when the agent acts and how it decides what to build. Then read sections 2, 5, 6 and 7, which define the names and data shapes that every other section uses.

## What changed from the original brief

Three answers in the Decisions log reshaped the product. Read these before the rest.

1. **The GitHub App is read-only (D6).** The brief had the agent open pull requests that commit parsers to the customer's repo, post a drift status check, and propose rewrite pull requests. None of that exists now. Parsers live in Bind's registry and apply at once. Review happens in the web app. A team that wants parsers in its repo exports them with the CLI and commits them itself. A team that wants a status check runs the CLI in its own CI.
2. **A parser is a declarative spec, not generated code (A8).** Read-only access, App Store rules and multi-tenant safety each rule out generated code. The spec is still versioned, reviewable, testable and exportable.
3. **The backend is written in Mesh (D2, D2b).** Mesh is the founder's own language and not yet production-stable. Bind dogfoods it. The plan keeps Mesh off the riskiest parts of the data path and measures it in the first two weeks. When Mesh is broken or missing a capability, the agent that finds the problem fixes it in Mesh, with no Rust packages or proxy of Bind's own (D21). Bind builds against the newest Mesh `main` (D19) and uses Mesh laws and proofs as widely as the checker allows (D20).

## 1. Decisions log

Each row records the question, the answer, and what the answer forces. Assumptions are calls made without asking. Override any of them.

Research fact sheets are in `.audit/research/`. Each fact in them carries a source URL and a verified or unverified mark. They were gathered on 2026-11-26, except `charts.md`, which is from 2026-12-01.

### Decisions

| ID | Question | Answer | Implications |
| --- | --- | --- | --- |
| D1 | Which customer languages do the SDK and code analysis support first? | Swift and TypeScript/Node. | Two SDKs and two call-site resolvers at launch. Python moves after launch. |
| D1a | Where does customer Swift code run? | Both Apple apps and server-side Swift. | The Swift SDK ships as Swift source, because binary XCFramework dependencies work on Apple platforms only (`swift.md`). It has a device path and a Linux server path. Most sampled Swift apps log through their own wrapper, so wrapper resolution is the main case for Swift code analysis. |
| D2 | Which languages is the service built in? | Mesh for the backend. SolidJS 2.0 for the web app, with the router left to the plan. | See D2b for Mesh and A2 for the router. |
| D2b | What is the founder's relationship to Mesh? | The founder built Mesh and wants this project to dogfood it. The project keeps a copy of the language so agents can fix what they find broken. | Changing the backend language is off the table. Bind is a dogfooding project. When something in Mesh is broken, the agent that hits it fixes Mesh as part of its task, and the fix goes upstream (section 18). A workaround is allowed only while a large fix is in progress. Bind builds the toolchain from source at the newest `main` (D19). |
| D3 | Which deployment models exist at public launch? | Hosted multi-tenant SaaS plus an optional parser and redaction runtime on the customer's side. | The parser logic runs in the hosted ingest, in Node, and in Swift on devices and Linux. That forces a parser format that is data with a small runtime per platform. |
| D4 | Which analytical store holds raw logs and structured events? | Self-hosted ClickHouse, plus whatever companion storage is best and cheapest. | The founder operates ClickHouse. Cloudflare's SQL engine on R2 is ruled out as the serving store (`cloudflare-and-r2.md`). R2 is the object store. |
| D5 | Where do ClickHouse, Postgres and the Mesh services run? | Hetzner plus Cloudflare was picked, then D5a required the US, with the note that another host may be needed. | Cloudflare stays in front. The US host is chosen in A9. |
| D5a | Where must customer data live at launch? | US only, later clarified by the founder: optimized for the US first where applicable, not a strict residency guarantee. | One US region. Storage and processing are in the US by default: OVHcloud US, R2 buckets in the `us` jurisdiction, and US model endpoints. Cloudflare may decrypt a request at the data center nearest the client, and that is accepted. No EU region at launch. The security page says where data is stored and makes no US-only transit claim (section 14). |
| D6 | What is the parser artifact, and where does it live? | The agent must not commit to customer repos. The GitHub App may only read. | Parsers live in the service's versioned registry. See "What changed from the original brief". |
| D7 | When does a newly generated parser start applying? | Right away. | A parser takes effect once it passes its own tests. Low-confidence parsers apply as provisional and enter the review queue. |
| D8 | How much time goes to the project, and when is launch? | Full-time. Calendar timeframes do not matter, because agents work on it around the clock in swarms. | The roadmap is a dependency graph of tasks an agent can execute and verify. Effort is relative size. Founder-only steps and wall-clock-bound steps are listed separately (section 18). |
| D9 | Which LLM provider carries customer code and log samples? | OpenRouter, probably running DeepSeek V4.1 Flash (the 10-17 version). | The model is `deepseek/deepseek-v4.1-flash-1017`. Zero retention needs request and account settings, and the plan also routes through the `us.openrouter.ai` host, which needs the Business plan (`openrouter-deepseek.md`). The headline price does not apply under those limits. See A12. |
| D10 | What is open source? | The SDKs, the parser spec format, its reference runtimes, and the CLI. The service remains outside this open-source licensing decision. | Apache-2.0, in the separate public `bind-oss` repo. On 2026-12-02 the founder explicitly requested that `snowdamiz/bind` be made public, and it is now public. Public code visibility does not itself grant an open-source license, change the staged product launch (D15, including private beta), or authorize exposing actual credentials. Existing secret-handling requirements remain. |
| D11 | Which auth provider? | Built in Mesh. | The service owns sign-in, sessions, organizations, roles and account security. SSO and SCIM are a later build. |
| D12 | Which billing provider? | Stripe Billing. | Usage meters carry the pricing metric. The founder registers for and remits sales tax. |
| D13 | What are customers charged for? | Per GB ingested, with AI use included. | One meter and unlimited seats. A fair-use cap bounds AI use per plan (section 16). |
| D14 | Which compliance targets? | A security page only, until a customer asks for an audit. | A security page, a data processing agreement and a sub-processor list ship at launch. Controls and evidence are still built from the first commit, so an audit later is cheap (section 14). |
| D15 | How is the launch staged? | Design partners, then a private beta, then public. | Each stage has entry criteria and exit tests (sections 17, 18 and 19). |
| D16 | What are the retention defaults? | Raw logs 30 days, parsed events 13 months. | `logs` and `events` are separate tables with separate TTLs. Re-parsing history reaches back 30 days. |
| D17 | Which price list? | $0.50 per GB up to 100 GB, $0.40 up to 1,000 GB, $0.30 above, with 5 GB free. | The cost model gives a margin before fixed costs of 50.6% with the cold volume and 35.4% without it, and break-even at public launch at 7,950 GB per month (section 16). No list at or below $0.50 reached the 60% the plan first aimed for. The storage spike in the first two weeks measures the two inputs that could change this, so the list is revisited then and nothing is published before. |
| D18 | How is the build executed, and by which models? | Parallelize as much work as possible with subagents, to finish as fast as possible. Design and visual work, meaning anything a person sees or interacts with, goes to Claude Opus 5.5 at `xhigh`, with Gemini 4 Neon at `xhigh` as the fallback when Claude usage is exhausted. Everything else goes to GPT-6.2 Sol at `xhigh`, and that includes Mesh, the SDKs, infrastructure, evals, docs text, and text output such as Slack and email messages. Revised on 2026-12-06 to restore Neon as the visual quota fallback, not as a primary model. | The coordinator starts eligible tasks in parallel, one subagent per task in its own worktree, within the section 18 integration limit, and treats a phase as a set of dependencies and not as a gate. Under the founder’s 2026-12-01 standing authorization, independently reviewed and qualified in-plan PRs merge promptly in dependency order; the applicable qualification, protected review and founder-only operational boundaries remain. Section 21 tags each of its 191 agent tasks with its model. Review and retries follow the same split. A fresh Opus or quota-fallback Neon subagent reviews visual work. A fresh Sol subagent reviews everything else. The subagent that wrote a change never reviews it. |
| D19 | Which Mesh version does Bind build against? | Always the latest. The language keeps changing and getting improvements and fixes, so Bind takes them as soon as they land. | `vendor/mesh` follows upstream `main` and is never held on an old commit. A CI job checks upstream every hour, moves the submodule to the newest `main`, and merges the move once the full suite and the law checks pass. A move that breaks Bind is fixed forward in Mesh or in Bind, whichever is wrong. Each Bind commit still records the exact Mesh commit it built with, so any release can be rebuilt (sections 15 and 18). |
| D20 | How much does Bind use Mesh laws and proofs? | As much as possible. Mesh recently added laws and proofs for pure policy code, and Bind should stress test them. Normal Mesh tests stay as well. | `meshc verify` checks a pure function against a law for every input in its model. Every pure decision function in Bind's Mesh code gets a law or a proof: retry eligibility, quotas, the grouped flush, the price list, roles, dashboard ownership, the alert state machine, and the loading invariants where the model fits. CI fails a pull request that breaks or deletes a law, or changes one without the `law-change` label. A law that the checker cannot handle yet becomes a Mesh track task. Laws never replace tests. Every function with a law keeps its `meshc test` regression test, and all Mesh code keeps its unit, integration and end-to-end tests (section 17). |
| D21 | Where do Mesh's gaps get filled? | In Mesh. The point of Bind is to dogfood Mesh and fill in its gaps, so Bind does not route around a gap with Rust packages of its own or a proxy in front of Mesh. | Bind has no `native/` directory and no Envoy. Each capability they provided becomes a Mesh track item (section 18): gzip and zstd, protobuf, a tar reader, RSA signing, tree-sitter, and an HTTP server with keep-alive, client certificate checks, HTTP/2, gRPC and an admission limit. Inside Mesh, a module may wrap an existing C or Rust library, as Mesh's crypto already does. A loader that misses its throughput target gets a faster Mesh, not a Rust kernel. These items now block parts of P0, P1 and P3, so those phases carry more Mesh work than before. Section 20 lists the risk. |
| D22 | Which job queue runs Bind's background work? | Mesh's built-in durable `Jobs`, dogfooded like the rest of Mesh. | Every queue in `worker` runs on `Jobs` on Postgres: repo sync, indexing, structuring, backfills, dashboards, alert evaluation, notifications, metering, rollups and retention. Bind writes no queue table of its own, so the notification outbox of an earlier draft became the `notify` queue (section 12). Bind uses the features `Jobs` already has instead of rebuilding them: enqueue in the same transaction as the state change, uniqueness and request keys, `effect_key`, per-job timeouts, `retry_after` and `snooze`, cron schedules, wake-ups after a commit, queue control and the runner event stream. A gap in `Jobs` is a Mesh track task (D21). The loader is not a job queue. It is the sequencer of section 6, which needs one ordered owner per shard. |

### Assumptions

| ID | Assumption | Why |
| --- | --- | --- |
| A1 | The plan lives in `docs/plan.md` and `docs/plan/`. | No path was named. |
| A2 | The router is `@solidjs/router` 2.0.1 in a Vite single-page app. | The founder left the router to the plan. It is the only router with a stable Solid 2 release (`solid2-frontend.md`). |
| A3 | Replaced by D21. Every Mesh gap is closed in Mesh, and Bind runs no front proxy. | The founder's answer on 2026-12-01. |
| A4 | The Node and Swift SDKs are plain TypeScript and plain Swift. The Mesh runtime is not embedded in customer processes. | A runtime fault inside a customer's app is an outage the service cannot hotfix. |
| A5 | Local development uses a single-node ClickHouse container, not DuckDB. | DuckDB lacks ClickHouse functions the queries need and cannot exercise row policies, quotas or TTL (`storage.md`). |
| A6 | The per-line matcher and extractor run in pure Mesh. A benchmark in the first two weeks shows how much Mesh compiler and runtime work they need to reach the target (M26). | No regex or string benchmark for Mesh exists (`mesh-lang.md`). D21 rules out a Rust kernel. |
| A7 | The GitHub App requests read permissions only: Contents, Pull requests, Metadata and Deployments. | Follows from D6. A check run needs a write permission. |
| A8 | A parser is a declarative spec executed by small runtimes and compiled to ClickHouse SQL for re-parsing. Developers can export specs and generated types with the CLI. | Follows from D3 and D6. |
| A9 | The US host is OVHcloud US, Rise range bare metal. Vultr is the second choice. | The founder asked for the best and cheapest option. The reference build is $1,154 per month on OVHcloud against $1,240 on Vultr and $2,117 on AWS on demand (`us-hosting.md`). |
| A10 | The working product name is Bind. | The project directory is named `bind`. |
| A11 | Charts use Apache ECharts 6.1 core behind one wrapper. Rechecked on 2026-12-01 against Vega-Lite, Observable Plot, AG Charts, Unovis, Chart.js, uPlot, Plotly and Highcharts. | It has no Solid dependency, it is the only free library that draws every chart primitive without a plugin or a paid tier, and coding agents know its typed option object well. No library has a Solid 2 adapter (`charts.md`). |
| A12 | The `fast` model tier is DeepSeek V4.1 Flash on US zero-retention endpoints. A `strong` tier takes escalations, chosen by evals from models with a strict US zero-retention route. | D9 names the default model. No public text-to-SQL score exists for it, so a measured fallback is needed (`openrouter-deepseek.md`). |
| A13 | The durable buffer between `gateway` and ClickHouse is R2 objects, not Kafka and not a local write-ahead log. | Replay without a broker. The Mesh file API cannot append large files today (`mesh-lang.md`). |
| A14 | The CLI is written in TypeScript and shares the TypeScript parser runtime. | One runtime to test. |
| A15 | The Node SDK covers Node 20 and later, Bun and Deno. Browser capture comes after launch. | D1 names Node. |
| A16 | Alert channels at launch are email, Slack and a signed webhook. | The smallest set that reaches a small team. |
| A17 | Infrastructure runs on systemd units managed by OpenTofu and a configuration tool. No Kubernetes. | Four binaries and two databases. |
| A18 | The founder creates accounts, holds production secrets, approves production deploys, decides changes outside standing merge authority, signs legal documents and talks to customers. The coordinator merges qualified in-plan Bind, Bind-OSS and Mesh PRs under section 18. Agents do everything else within the plan. | Follows from D8 and the founder’s standing merge authorization of 2026-12-01. |
| A19 | Design partners start when the structuring agent works (P4), before dashboards exist. | Their repos and logs are the evaluation set (D15). |
| A20 | `events` rows older than 30 days live on an object storage disk, not on NVMe. `events` carries a compact sequence number in place of the random record ID. | D4 asked for the best and cheapest companion storage. The cost model found that 13 months of `events` on replicated NVMe costs more per GB than most competitors charge (section 16). |
| A21 | Sign-in with GitHub uses a GitHub OAuth App that is separate from the read-only GitHub App. | Reading a verified email address needs the `user:email` scope. Keeping it apart leaves the GitHub App at four read permissions (A7). |
| A22 | The billing meter is a ledger that `loader` writes per segment and project in the finish transaction, for eligible records of the durable selected batch copy. `gateway` uses an in-memory counter for quota enforcement and writes stream registrations to Postgres before appending to R2. | The gateway counter is not the bill. Exactly-once charging depends on preserving batch ownership and ledger state across replay and failover (sections 6 and 13); registration durability is a separate gate (sections 6 and 15). |

## Research fact sheets

| File | Covers |
| --- | --- |
| `.audit/research/prior-art-and-benchmarks.md` | Drain, Brain, LILAC, Loghub-2.0, LLM-SrcLog, Matryoshka, evaluation repos |
| `.audit/research/market-and-pricing.md` | Competitors and per-GB log pricing |
| `.audit/research/storage.md` | ClickHouse design, pricing and alternatives |
| `.audit/research/platform-facts.md` | GitHub App mechanics, OTLP logs, LLM data retention |
| `.audit/research/mesh-lang.md` | What Mesh supports today against the backend's needs |
| `.audit/research/cloudflare-and-r2.md` | Cloudflare's analytics stack on R2 and hosting options |
| `.audit/research/solid2-frontend.md` | Solid 2.0 library support and the router choice |
| `.audit/research/charts.md` | Chart libraries compared for coverage, agent fit and accessibility, on 2026-12-01 |
| `.audit/research/swift.md` | Swift logging APIs, call-site capture, iOS SDK constraints |
| `.audit/research/us-hosting.md` | US hosting options and prices for self-hosted ClickHouse |
| `.audit/research/openrouter-deepseek.md` | OpenRouter routing controls and DeepSeek V4.1 Flash endpoints |

## Review record

Three model families reviewed the whole plan independently: Claude Opus, GPT and Grok. A fourth reviewer, Gemini, failed twice and returned nothing. A GPT reviewer then checked the fixes.

| Round | Reviewers | Findings | Outcome |
| --- | --- | --- | --- |
| 1 | Claude Opus, GPT | 35 | Fixed. Five defects were raised by both reviewers independently. |
| 2 | Grok, reading the plan after the first fixes | 14 | Fixed. Five of the first fixes were incomplete. |
| 3 | GPT, checking the fixes | 12 | Fixed. Eleven were in the loading protocol. |

One finding was dismissed. A reviewer rated Cloudflare decrypting traffic outside the US as a broken decision, and the founder clarified D5a.

Most findings were of one kind: a crash, a pause or a retry at one exact point in the loading protocol that loses, doubles or miscounts a record. Each round found new ones, including in the previous round's fixes. Review does not converge on that protocol, so the plan changed its method in two ways. The events rollup is recomputed from its base table and never patched. The loading protocol is checked by an executable model and a schedule simulator, which is the first loader task (section 6, T1.4.0). The historical model and its fixes are evidence of bounded runs against that model, not a proof of the revised protocol or the behavior of the actual stores. Applicable Mesh theorems, model requalification and live-store qualification are separate obligations.

## What is not verified

- **The loading protocol in section 6.** It is the best current statement, and it is not proven. Expect the simulator to find more defects. In particular, the model's atomic Postgres transitions do not prove that committed stream registrations, batch owners, deletion and visibility state survive failover or restore; detecting missing committed metadata and establishing recovery completeness require live qualification.
- **The third fix round.** No reviewer has read it.
- **Section 16's method.** Reviewers criticized the first cost method, and the final pass answered each point. No reviewer has read the final pass. The script's own check confirms that the section matches its output.
- **Facts the design rests on that no one has tested.** A ClickHouse row policy on a custom setting sent with `readonly=1` (section 9). R2 as a ClickHouse disk and backup target. R2 listings showing an object as soon as its PUT returns. Mesh throughput for `gateway` and `loader`. Each has a gate in the first two weeks (section 21).
- **How much of Bind the Mesh laws checker can take.** Automatic laws need `Int` and `Bool` parameters and results, and they do not take `String`. Proofs cover lists, tuples and declared types. Section 17's list of law targets is a starting point. Each law that the checker refuses becomes a Mesh task (M17).
- **Numbers marked as starting values.** Every accuracy target in section 17, every weight and threshold in sections 4, 8 and 10, and every token count in section 16 is a hypothesis until its first measured run.

## Decisions still open for the founder

1. **OVHcloud install fee or 12-month commitment.** The fee is $748 for the first stage. Section 15 recommends paying it and committing at the second stage.
2. **The price list after the storage spike.** D17 is revisited when the spike reports.
3. **What to do if no object store passes the cold volume gate.** `events` then stay on NVMe, the margin on the chosen list is 35.4%, and the choice is between that margin, a higher list, and a shorter default retention for `events`.
4. **Retroactive PII classification and repair.** Decide the historical scope and permitted treatment of values already stored when a reviewer adds or tightens a PII rule, including events with expired source logs, edge rows, pinned or frozen work, archives and backups; decide the allowed repair, suppression or removal and its deadlines. Ordinary parser corrections do not answer this question. Until the policy and its implementation are qualified, affected data whose safety cannot be established is withheld (sections 6 and 14).
