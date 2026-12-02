# 2. Architecture overview

This section names every component, the data each one owns, and the five main data flows. Later sections refine one component each and use the names defined here.

"Bind" is the working product name, taken from the project directory.

## The design in eight rules

1. **Accept, then think.** The gateway makes a batch durable and replies. All matching, parsing and enrichment happen after that, in the loader. A parser bug can delay data. It cannot lose data.
2. **Code handles lines. Models handle shapes.** A model is called once per new log shape, never per line. The loader counts both, so the ratio is a number on a dashboard, not a hope.
3. **The source code is the schema source.** A read-only GitHub App feeds a static index of every logging call site. Known shapes come from that index before the first log arrives.
4. **Dashboards point at meaning, not at text.** A dashboard item references an event type and its fields. Event types survive log statement edits, so a reworded log line does not break a chart.
5. **A parser is data.** It is a declarative spec that four small runtimes execute. Nothing a customer or a model writes can run as code in the service.
6. **Every number comes from a query.** Dashboard items and chat answers are produced by executing a validated query. The model never types a metric value.
7. **One writer per project.** Each project's matcher state has a single owner, so no lock protects shared mutable state.
8. **Derived data is replaceable.** Raw logs are the record. Parsed events carry the parser version and the generation that wrote them. A re-parse writes a new generation and then hides only the older parses in its exact replacement membership, so re-parsing never rewrites rows in place (section 6).

## Components

```mermaid
flowchart LR
  subgraph Customer
    SDKN["Node SDK"]
    SDKS["Swift SDK"]
    OTEL["OTel SDK or Collector"]
    REPO["GitHub repo"]
    CLI["bind CLI"]
  end
  subgraph Edge
    CF["Cloudflare proxy"]
    PAGES["Static web app"]
  end
  subgraph Service["Bind service, OVHcloud US"]
    GW["gateway"]
    LD["loader"]
    API["api"]
    WK["worker"]
    PG[("Postgres")]
    CH[("ClickHouse")]
  end
  R2[("R2 segments and backups")]
  LLM["OpenRouter"]
  GH["GitHub API"]
  STRIPE["Stripe"]
  NOTIFY["Email, Slack, webhooks"]

  SDKN --> CF
  SDKS --> CF
  OTEL --> CF
  CLI --> CF
  CF --> GW
  CF --> API
  GW --> R2
  R2 --> LD
  LD --> CH
  LD --> PG
  API --> PG
  API --> CH
  WK --> PG
  WK --> CH
  WK --> R2
  WK --> LLM
  API --> LLM
  WK --> GH
  API --> GH
  REPO --> GH
  API --> STRIPE
  WK --> NOTIFY
  PAGES --> CF
```

### Processes

Four Mesh programs make up the backend. Each one is a native Linux binary.

| Process | Owns | Talks to |
| --- | --- | --- |
| `gateway` | Ingest endpoints, ingest key checks, per-project rate limits, the pre-durable scrubber, segment writes. | R2, Postgres (key table, usage totals and stream registration). |
| `loader` | Segment reads, the matcher, parser execution, field redaction, ClickHouse inserts, new-shape detection. | R2, ClickHouse, Postgres. |
| `api` | The JSON API for the web app, CLI and SDK configuration. Sign-in and sessions. The query module. Chat sessions over WebSocket. Stripe and GitHub webhooks. | Postgres, ClickHouse, OpenRouter, Stripe, and GitHub for sign-in and the installation check only. |
| `worker` | Mesh durable `Jobs` runners (D22): repo sync, call-site indexing, the structuring agent, the dashboard agent, drift analysis, backfills, alert evaluation, notifications, usage metering, rollups, retention. | Postgres, ClickHouse, R2, OpenRouter, GitHub, notification channels. |

Three shared modules are compiled into more than one process.

- `registry` reads and writes templates, parser specs, event types and field semantics in Postgres. It publishes versioned snapshots that the loader and the SDKs consume.
- `query` is the only code that reads ClickHouse on behalf of a user. It compiles the query IR and logical SQL into tenant-scoped ClickHouse SQL and runs it under limits (section 7 and section 9).
- `llm` is the only code that calls OpenRouter. It applies the redaction guard, provider routing rules, budgets and metering (section 10 and section 14).

### Supporting pieces

| Piece | Role |
| --- | --- |
| Cloudflare | DNS, TLS, HTTP/2 and HTTP/3 toward clients, DDoS protection, WAF rules, and hosting for the static web app. |
| TLS and HTTP in Mesh | `gateway` and `api` take connections from Cloudflare themselves. The Mesh HTTP server terminates TLS and checks Cloudflare's client certificate. Bind runs no front proxy (D21). The server gains keep-alive, HTTP/2, gRPC, a larger body limit and an admission limit as Mesh track items (M2 to M4, M27 to M29 in section 18). Until gRPC lands, OTLP arrives over HTTP only. |
| R2 | Three buckets in the `us` jurisdiction. `segments` is the write-ahead log and seven-day replay buffer. `backups` holds ClickHouse and Postgres backups. `exports` holds customer exports and the paid long-retention archive. |
| Mesh additions | Capabilities Bind needs that Mesh gains for it: gzip and zstd, protobuf, a tar reader, RSA signing and tree-sitter (D21). They live in `mesh-lang` and reach Bind with the hourly bump. Bind ships no Rust crates of its own. |
| SDKs and CLI | `@bind/node`, the `Bind` Swift package, and `@bind/cli`. Open source under Apache-2.0 in a separate public repo. |
| Vendored Mesh | The Mesh repo is a git submodule at `vendor/mesh` that follows the newest upstream `main` (D19). Bind dogfoods Mesh, so agents fix what they find broken there and open pull requests upstream. |

## Data ownership

| Store | Holds | Retention |
| --- | --- | --- |
| R2 `segments` | Scrubbed raw batches, zstd NDJSON, one stream slot per flush. | Payloads eligible for retirement 7 days after the unit is done; keep unloaded, quarantined and recovery-needed payloads and preserve slot markers (section 6). |
| ClickHouse `logs` | One row per log record, with body text, template ID and transport attributes. | 30 days by default. |
| ClickHouse `events` | At most one visible row per parsed record across generations, with typed fields in slot columns. No body text. The newest 60 days sit on NVMe, older rows on an object storage disk. | 13 months by default. |
| ClickHouse rollups | Per-minute counts per template and per event type. | 13 months by default; longer-than-source aggregate semantics still need qualification (section 6). |
| Postgres | Accounts, projects, keys, the registry, the call-site index, dashboards and their history, chat threads, alert rules and state, jobs, usage, the audit log, stream and load manifests, durable project batch owners, generation memberships, deletion journal and rollup invalidations. | Life of the account for account data; durable batch owners for the project lifetime; preserve recovery state for the reference lifetimes in section 6. |
| Worker local disk | Repo checkouts for analysis. | 24 hours, then deleted. |

## The core data shapes

Every component passes one of these six shapes. Sections 4, 5, 6 and 7 give the full field lists.

| Shape | Meaning | Created by |
| --- | --- | --- |
| `RawRecord` | One log record as received: identity, time, severity, a body that is a string or an object, optional SDK-captured template and arguments, optional call site, transport attributes. | `gateway` |
| `CallSite` | One logging call in the repo at one commit: file, line, logger API, a skeleton of literal segments and holes, and the source text of each hole. | `worker` (indexer) |
| `Template` | One concrete log shape that the matcher recognizes. It comes from a call-site skeleton, from an SDK-captured template, or from mining. | `registry` |
| `EventType` | The stable meaning that one or more templates express, such as `order.paid`. It owns the field list and the slot assignment. | structuring agent, through `registry` |
| `ParserSpec` | The versioned, declarative rule that turns a matched record into typed fields for one template. | structuring agent, through `registry` |
| `ItemSpec` | One dashboard item: a query, a visualization primitive and its configuration. | dashboard agent, chat agent, or a user |

Three relations hold the model together.

- A `Template` belongs to exactly one `EventType`. When a developer rewords a log statement, the new template joins the same event type.
- A `ParserSpec` belongs to one template. Each record in `events` stores the spec version that produced it.
- An `ItemSpec` references event types and fields by ID. It never references a template, a slot column or a regex.

## Flow 1. A known log shape

No model is involved. This path carries more than 99.9% of lines.

```mermaid
sequenceDiagram
  participant S as SDK or OTel client
  participant G as gateway
  participant R as R2 segments
  participant L as loader
  participant P as Postgres
  participant C as ClickHouse
  S->>G: POST batch with ingest key
  G->>G: check key and rate limit, decode, scrub secrets
  G->>P: establish durable stream registration before first append
  G->>R: conditional PUT of stream slot, grouped flush
  G-->>S: 200 after qualified registration and append confirmation
  L->>P: claim load unit, pin snapshot and policy
  L->>R: read claimed segments
  L->>P: select durable batch owners
  L->>L: match, parse and redact selected records
  L->>P: persist prepared manifest and dirty intent
  L->>C: insert fenced chunks, verify exact membership
  L->>P: record completion and finish unit
```

1. The client sends a batch. The gateway checks the ingest key against a cached copy of the key table and applies the project's rate limit.
2. The gateway decodes the batch into `RawRecord` values and runs the pre-durable scrubber, which masks secrets and common PII patterns.
3. The gateway groups requests for up to 500 ms, 8 MB or 350 held requests on the node, writes a stream slot conditionally to R2, and answers 200 only after confirming its durable append and qualified stream registration and authority (section 6). An unconfirmed append after retry answers 503 with `Retry-After`; the SDK retries and the loader settles the old stream as in section 6.
4. The loader for that shard claims the segment, gives it an ordinal from the shared Postgres sequence, and reads it with its neighbors as one load unit. It pins the snapshot, per-project load policy and target incarnation, and loads only the durable selected copy of each project and batch ID, even after the hot cache expires. For each eligible record it finds the template. A record with an SDK call-site key or template hash resolves by table lookup. Any other record goes through the prefix-tree matcher.
5. The loader runs the template's parser spec, applies field-level redaction, and inserts into `logs` and `events`. It persists prepared outputs and exact chunk membership before fenced admission. Recovery checks completeness of the current metadata across failover, drains earlier attempts and verifies membership before repairing missing identities; insert tokens are only a second guard. Finish records the ledger and watermark transactionally. Rollups follow the visible base rows and dirty-range protocol of section 6.

## Flow 2. An unfamiliar log shape

The model sees the shape once. The loader never waits for it.

```mermaid
sequenceDiagram
  participant L as loader
  participant P as Postgres registry
  participant W as worker
  participant X as call-site index
  participant M as llm module
  participant C as ClickHouse
  L->>L: no template matches, mine a provisional cluster
  L->>C: insert logs rows with the provisional template
  L->>P: record the cluster and up to 20 samples
  P->>W: new-shape job, one per cluster
  W->>X: align the mined shape with call-site skeletons
  W->>M: skeleton, code context, redacted samples
  M->>M: redaction guard, fail closed
  M-->>W: candidate parser spec with evidence
  W->>W: validate against every sample, reject unsupported fields
  W->>P: publish template, event type, parser spec
  P-->>L: registry snapshot version changes
  W->>C: backfill frozen eligible history
```

1. The matcher finds no template. The loader's miner groups the record with similar unknown records into a provisional cluster. The rows still land in `logs` at once, so the log viewer shows them.
2. The loader stores the cluster and a bounded sample set in Postgres. The registry enqueues one durable job per cluster, not per line.
3. The worker aligns the mined shape against the call-site index. Alignment is plain token comparison. If one call site wins, the worker loads the enclosing function and the definitions it references.
4. The `llm` module redacts the samples and the snippet. If redaction fails, the call does not happen, and the cluster stays provisional with generic field names.
5. The model returns a parser spec. The worker runs it against every stored sample and drops any field that has no evidence in the code or the samples (section 10).
6. The registry publishes the result. The loader adopts it when pinning a new unit. A durable backfill job waits for the frontier and fills `events` from the eligible membership and source frozen at generation open (section 6).

When no call site aligns, the worker falls back to inference from samples alone and marks the spec as low confidence.

## Flow 3. Dashboard generation

```mermaid
sequenceDiagram
  participant T as trigger
  participant W as worker, dashboard agent
  participant Q as query module
  participant M as llm module
  participant P as Postgres
  participant U as web app
  T->>W: first events structured, schema change, or weekly review
  W->>P: load catalog, field statistics, entity links, current dashboard, usage
  W->>W: generate candidate metrics from archetypes
  W->>M: rank candidates, group into pages, write titles
  M-->>W: plan as ItemSpec patches
  W->>Q: execute every candidate query under limits
  Q-->>W: rows and health checks
  W->>W: drop empty, flat or duplicate items, respect user-owned items
  W->>P: write new dashboard revision and changelog entry
  P-->>U: dashboard updates, changelog shows what and why
```

1. A trigger fires. Triggers are the first structured events in a new project, a new event type or field, a weekly review, and a user request.
2. The agent loads the schema catalog, field statistics from rollups, entity links, the current dashboard, and usage signals such as views, pins and deletions.
3. Deterministic archetypes propose candidate metrics from field meanings. A money field proposes revenue. A shared user ID across ordered events proposes a funnel.
4. The model ranks and arranges candidates. It can only emit `ItemSpec` patches that reference catalog IDs.
5. The `query` module executes each candidate. Items with no data, no variance or a duplicate query are dropped.
6. The agent applies patches to agent-owned items. A patch that touches a pinned or user-edited item becomes a suggestion instead.
7. The new revision and a changelog entry are saved. The developer can revert any entry.

## Flow 4. A chat request

```mermaid
sequenceDiagram
  participant U as developer
  participant A as api, chat agent
  participant M as llm module
  participant Q as query module
  participant C as ClickHouse
  participant P as Postgres
  U->>A: question over WebSocket
  A->>M: question, catalog summary, tool list
  M-->>A: tool call, look up schema
  A-->>M: matching event types and fields
  M-->>A: tool call, run query
  A->>Q: query IR or logical SQL
  Q->>C: tenant-scoped SQL under limits
  C-->>Q: rows
  Q-->>A: rows, executed SQL, statistics
  A-->>M: result summary
  M-->>A: answer text with result references
  A->>A: bind references to executed results, reject untraceable numbers
  A-->>U: streamed answer, chart, query and sample rows
  U->>A: "save this to the Revenue page"
  A->>P: new ItemSpec in a new dashboard revision
```

1. The developer asks a question. The chat agent runs in the `api` process and streams over WebSocket.
2. The model works through tools: schema lookup, query execution, code search, log search, and dashboard edits.
3. Every query goes through the `query` module, which scopes it to the project and enforces time, row and memory limits.
4. The model writes its answer with references to query results. The `api` process substitutes the real values and rejects any number that no executed query produced.
5. The result renders in chat with the same primitives the dashboard uses. It stays ephemeral unless the developer asks to save it.

## Flow 5. Alerting

```mermaid
sequenceDiagram
  participant J as worker, alert evaluator
  participant P as Postgres
  participant Q as query module
  participant C as ClickHouse rollups
  participant N as notifier
  participant U as developer
  J->>P: load due rules, grouped by project
  J->>Q: one batched query per project and window
  Q->>C: read rollups or events
  C-->>Q: current values
  Q-->>J: values per rule
  J->>J: step each rule's state machine
  J->>P: persist state, open or resolve incidents
  J->>N: enqueue notifications with idempotency keys
  N-->>U: email, Slack or webhook
  U->>P: acknowledge or silence in the web app
```

1. A `Jobs` cron schedule in the worker enqueues `alerts.evaluate`, which loads the rules that are due and groups them by project.
2. The evaluator batches rules into as few queries as possible and prefers rollups.
3. Each rule is a small state machine: `ok`, `pending`, `firing`, `resolved`. The evaluator steps it and persists the new state.
4. Each notification is a `notify.send` job, enqueued in the transaction that changes the state, with a uniqueness key, so a retried evaluation never enqueues the same notification twice. Delivery to a channel is at least once (section 12).
5. Alert evaluation uses no model. A model only helps write a rule when a developer asks in chat.

## How versions tie to commits and deploys

- Every record carries `release`, which the SDK sets from the build (a git SHA when available, otherwise a version string). OTel clients send it as `service.version`.
- The worker indexes call sites per commit. The `releases` table maps each release to a commit when the mapping is known.
- A reworded log statement creates a new template under the same event type. Both templates stay active, because old releases keep running. The matcher tells them apart by their text.
- A change in field meaning creates a new parser spec version with a `valid_from_commit`. Records from older releases keep using the older version.
- Re-parsing history writes new `events` rows under a new generation, hidden until the job finishes. The cutover is one Postgres transaction that reveals the new generation, publishes its exact replacement membership and invalidates affected rollup buckets. Older parses outside that membership stay visible. A durable background job deletes superseded rows only when the write fence, visibility and restore policy permit it (section 6).

## Where each requirement of the brief lands

| Requirement | Component | Section |
| --- | --- | --- |
| Drain-style deterministic matcher | `loader` matcher | 6 |
| Call-site location and field inference | `worker` indexer and structuring agent | 4, 10 |
| Reviewable parser and typed schema | `registry`, `ParserSpec`, in-app review, CLI export | 5 |
| Parsers tied to commits and deploys | `releases`, template lineage, parser versions and generations | 5, 6 |
| Log drift check | `worker` drift analyzer, in-app inbox, CLI step in customer CI | 11 |
| Structured-logging rewrite proposals | Suggested diffs in the web app and CLI | 11 |
| Parsers in the customer's pipeline | Edge runtime inside the Node and Swift SDKs | 5, 14 |
| Redaction, fail closed | `gateway` scrubber, `loader` field redaction, `llm` guard | 14 |
| Blank-slate dashboards | Dashboard agent, primitive library | 7, 8 |
| Chat with executed answers | Chat agent, `query` module | 9 |
| Alerts | `worker` alert evaluator | 12 |
| More than 99.9% of lines handled by code | `loader` counters, per-project ratio metric | 6, 16, 17 |
