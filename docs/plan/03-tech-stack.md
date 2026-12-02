# 3. Tech stack

This section lists every technology choice, the decision or evidence behind it, and what it costs. Decision IDs (D and A rows) refer to the Decisions log in `docs/plan.md`. Research files are in `.audit/research/`.

## Backend

| Layer | Choice | Why | Cost of the choice |
| --- | --- | --- | --- |
| Service language | Mesh at the newest upstream `main`, built from source with Rust and LLVM 21 | D2 and D2b. The founder built Mesh and dogfoods it here. Actors, supervision trees and Postgres-backed durable jobs fit the four processes. | Mesh calls itself not production-stable. Durable `Jobs` landed days ago and exists on `main` only (`mesh-lang.md`). Section 20 lists the mitigations. |
| Mesh additions | gzip and zstd, protobuf, a tar reader, RSA signing and tree-sitter, added to Mesh itself (D21) | D21. Bind dogfoods Mesh, so a missing capability goes into the language, its runtime or a `mesh-lang` package, not into Bind. A Mesh module may wrap an existing C or Rust library, as Mesh's crypto already does. | Each addition is Mesh track work before the Bind feature that needs it (section 18). Wrapped C and Rust code can still fault and kill the process, so tar unpacking and tree-sitter parsing run inside durable job attempts, which are separate OS processes. |
| Front proxy | None. Cloudflare connects straight to `gateway` and `api`, which terminate TLS with `HTTP.serve_tls` | D21. Keep-alive, client certificate checks, HTTP/2, gRPC and an admission limit go into the Mesh HTTP server (M3, M4, M27 to M29). | OTLP/gRPC waits for M28. Until M3 lands, every request from Cloudflare opens a new TLS connection. |
| Job queue | Mesh durable `Jobs` on Postgres, for every background job | D22. Built into Mesh, so Bind dogfoods it. Transactional enqueue, retries, uniqueness, cron, queue control, and a fresh OS process per attempt for untrusted work (`mesh-lang.md`). | `Jobs` is weeks old. The P0 soak (T0.3.7) tests every feature Bind uses before anything depends on it. |
| Control-plane database | PostgreSQL, self-managed, primary and one replica | Mesh ships a Postgres driver with TLS, pooling, transactions and migrations, and its durable jobs run on Postgres (`mesh-lang.md`). | No public `LISTEN` and `NOTIFY` in the Mesh driver, so change propagation uses short polling. Failover is a runbook at first. |
| Analytical store | ClickHouse 26.2 or later, self-hosted, two replicas and three Keeper nodes | D4. One SQL dialect for dashboards, chat and backfills. Funnel, retention and quantile functions are built in. The `text` index for search is generally available from 26.2 (`storage.md`). | The founder operates it. Section 15 covers Keeper, upgrades and backups. |
| Durable ingest buffer | R2 objects, one per grouped flush | A13. Replay without a broker. ClickHouse advises against Kafka by default (`storage.md`). | Up to 500 ms plus one R2 round trip before a client is acknowledged. |
| Object storage | Cloudflare R2, `us` jurisdiction | D4 and D5. $0.015 per GB-month and no egress fee (`cloudflare-and-r2.md`). | ClickHouse documents no R2 compatibility. Backup and restore to R2 is tested in the first two weeks. OVHcloud object storage is the fallback for backups. |
| LLM gateway | OpenRouter at `us.openrouter.ai`, US zero-retention endpoints only | D9. One OpenAI-compatible HTTP API, model set per task in configuration. | Needs the Business plan with an 8% credit fee. No batch discount under zero retention (`openrouter-deepseek.md`). |
| Default model | `deepseek/deepseek-v4.1-flash-1017`, the `fast` tier | D9. Open weights, 1M context, tools and JSON-schema output. US zero-retention endpoints cost about $0.04 to $0.08 per million input tokens (`openrouter-deepseek.md`). | No public text-to-SQL score exists for it. Section 17 measures it before anything depends on it. |
| Escalation model | The `strong` tier, picked by evals from models with a strict US zero-retention route | A12. Candidates today: `anthropic/claude-sonnet-5.5`, `anthropic/claude-opus-5.5`, `openai/gpt-6.2-sol`, `moonshotai/kimi-k3.1-pro`. | Costs 25 to 100 times more per token than the `fast` tier, so escalation rate is a tracked metric. |
| Auth | Built in Mesh. GitHub OAuth and email magic links, sessions in Postgres | D11. | The service owns account security. SSO and SCIM are a later build. |
| Email | A transactional email provider's HTTP API | Mesh has no SMTP (`mesh-lang.md`). | One more sub-processor. The provider is picked at implementation from those with a US region. |
| Billing | Stripe Billing with usage meters and Stripe Tax | D12. Plain HTTP and HMAC-signed webhooks, which Mesh supports today. | The founder registers for and remits sales tax. |

## Edge and hosting

| Layer | Choice | Why | Cost of the choice |
| --- | --- | --- | --- |
| Edge | Cloudflare proxy, WAF and Pages | D5. TLS, HTTP/2 and HTTP/3 toward clients, DDoS protection, and static hosting for the web app. | Ingest traffic passes through a third party. Cloudflare is a sub-processor. |
| Compute | OVHcloud US bare metal, Rise range, private network over vRack | A9. Cheapest credible US option in the research. A Rise-5 with 24 cores, 128 GB and 2 x 1.92 TB NVMe is $247 per month. The full reference build is $1,154 per month, or $874 consolidated (`us-hosting.md`). OVHcloud lists SOC 2 and ISO 27001 for its US data centers. | 1 Gbps private links, an install fee or a 12-month commitment, and unknown delivery time. Vultr is the second choice. |
| Provisioning | OpenTofu for servers and DNS, a configuration tool for hosts, systemd units for processes | A19. Four binaries and two databases do not need an orchestrator. | No autoscaling. Capacity is planned by hand, with rules in section 15. |
| Service monitoring | A `/metrics` handler in each Mesh process, a single-node metrics store, Grafana, an external uptime checker, and the product on its own logs | Mesh ships no metrics exporter (`mesh-lang.md`). | The metrics handler is new Mesh code. |

## Web app

| Layer | Choice | Why | Cost of the choice |
| --- | --- | --- | --- |
| Framework | SolidJS 2.0, TypeScript, Vite with `@solidjs/vite-plugin` | D2. A client-rendered app with a separate API needs no server framework (`solid2-frontend.md`). | Solid 2.0.0 was published on 2026-11-17. Twenty issues were opened in its first days (`solid2-frontend.md`). Versions are pinned and upgraded on purpose. |
| Router | `@solidjs/router` 2.0.1 | A2. The only router with a stable Solid 2 release. | TanStack Router has richer search-param handling. Revisit when its Solid 2 line is stable. |
| Charts | Apache ECharts 6.1 core with the canvas renderer, behind one wrapper component | A11. No Solid dependency. The only free library that covers every chart primitive in section 7 without a plugin or a paid tier. AG Charts keeps heatmap, funnel and histogram in its paid tier, and Vega-Lite has no funnel (`charts.md`). | ECharts has no keyboard navigation, so the wrapper adds one shared keyboard layer. Larger bundle than uPlot. Loaded on demand per chart type. |
| Lists and tables | `virtua` for virtual scrolling, plain table components | `virtua` has a stable Solid 2 release. The TanStack table and virtual adapters do not (`solid2-frontend.md`). | Table features such as column resize are written in-house. |
| Dashboard editing | `gridstack`, framework-free | The Solid drag libraries are Solid 1 only (`solid2-frontend.md`). | A thin adapter keeps grid state in sync with Solid signals. |
| Components | A small in-house set on native elements, the `dialog` element and the Popover API | No headless kit has a stable Solid 2 release. Kobalte is alpha, Ark UI v6 is unreleased (`solid2-frontend.md`). | Accessibility is the project's own work and is tested (section 17). Revisit when Kobalte 2 is stable. |
| SQL display | CodeMirror 6 through `solid-codemirror` 3.0.0 | Stable on Solid 2. | None of note. |
| Chat rendering | `marked` with a strict sanitizer | Framework-free. The Solid markdown packages are Solid 1 only. | The sanitizer allow list is the project's own. |
| Tests | Vitest, `@solidjs/testing-library` (release candidate), Playwright | The testing library has no stable Solid 2 release yet. | Component tests may break on a library update. Playwright end-to-end tests carry the weight. |

## SDKs and CLI

| Piece | Choice | Why |
| --- | --- | --- |
| Node SDK | TypeScript, no run-time dependencies, ESM and CommonJS builds, Node 20 and later, Bun, Deno | A4 and A15. A logging SDK must not bring a dependency tree into a customer's app. |
| Swift SDK | Swift source package. iOS 15, macOS 12 and Linux. The swift-log backend and the `#log` macro are separate products of the package | D1a and A4. Source distribution is the only form that works on Apple platforms and on Linux. Separate products keep swift-log and swift-syntax out of apps that do not use them. |
| Parser runtimes | Hand-written segment scanners in Mesh, TypeScript and Swift, plus a SQL compiler | A8. No dependence on any regex engine's dialect. |
| CLI | TypeScript, published as `@bind/cli`, with single-file binaries for teams that have no Node | A14. It reuses the TypeScript parser runtime. |
| License | Apache-2.0 for SDKs, the spec format, the runtimes and the CLI | D10. |

## Repositories

| Repo | Visibility | Contents |
| --- | --- | --- |
| `bind` | Public (D10) | `services/` (the four Mesh programs), `lib/` (Mesh modules), `web/`, `infra/`, `evals/`, `docs/`, and `vendor/mesh` as a submodule |
| `bind-oss` | Public | `sdk-node/`, `sdk-swift/`, `cli/`, `spec/` (JSON Schema and conformance vectors), `runtime-ts/`, `examples/` |
| `mesh-lang` | Public, existing | Fixes go here by pull request from the submodule. `bind` picks each one up with the next hourly bump. |

## Choices considered and rejected

| Rejected | Instead | Reason |
| --- | --- | --- |
| Kafka or Redpanda as the ingest buffer | R2 segments | A broker is one more cluster for one person to run, and ClickHouse advises against it unless replay is needed. R2 gives replay. |
| Kubernetes | systemd on bare metal | Four binaries. An orchestrator adds more failure modes than it removes at this size. |
| ClickHouse Cloud | Self-hosted | D4. The founder chose to self-host. The SQL is the same, so moving to the managed service later is a data copy, not a rewrite. |
| Cloudflare Basin SQL as the serving store | ClickHouse | A 10 MB minimum charge per query, a 10,000-row limit, and data visible 60 to 300 seconds after ingest (`cloudflare-and-r2.md`). |
| Generated parser code | Declarative spec | A8. Read-only GitHub access and App Store rules. |
| The ClickHouse JSON type for fields | Slot columns | 1,024 dynamic paths per table by default, shared by all tenants (`storage.md`). |
| Embedding the Mesh runtime in SDKs | Plain TypeScript and Swift | A4. A fault in a customer's app cannot be hotfixed. |
| A hosted auth provider | Built in Mesh | D11. |
| Claude through Bedrock or the Anthropic API | OpenRouter with DeepSeek | D9. |
| A local-disk write-ahead log in `gateway` | R2 segments | The Mesh file API cannot append large files today (`mesh-lang.md`). |
| Envoy or another front proxy | TLS, HTTP/2 and gRPC in the Mesh HTTP server | D21. A proxy would hide the gaps that Bind exists to find and fill. |
| Rust native packages in Bind | Mesh additions | D21. Each capability goes into Mesh, where other Mesh programs can use it too. |
