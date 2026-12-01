# 9. Chat agent design

The chat agent answers a developer's question about their project by running queries and binding the results into its answer. This section covers the tools, the safety rules for model-written SQL, how answers stay tied to executed results, the conversation loop, latency, guardrails, code search, cost and evaluation.

## The agent is a tool loop in `api`

A turn starts when a question arrives over WebSocket and ends when the answer is checked and sent. The model runs on the `fast` tier and works only through the tools below. Every tool executes in `api` under the session's project. No tool takes a project ID.

One turn may use 8 model calls, 10 tool calls, 6 queries, 3 repair attempts and 90 seconds. A turn moves to the `strong` tier when the `fast` tier fails query validation twice, or when the developer clicks "Try harder". The starting assumption for section 16 is that 5% of turns do.

## Tools

| Tool | Input | Output to the model | Limits | On failure |
| --- | --- | --- | --- | --- |
| `get_schema` | `query` text or an `evt_` ID | Event types with ID, name, description, view name and 7-day volume. Fields with ID, name, type, semantic, unit and null rate. Entities. | 20 event types, 40 fields per event type, 2,500 tokens. Reads Postgres only. | An unknown ID returns the nearest names. No match returns the top 10 event types by volume. |
| `run_query` | Exactly one of `ir` (query IR) or `sql` (logical SQL), plus `purpose` | A result ID, columns with types, the row count, the first 50 rows, a truncation flag and the duration | The chat limits below. The model sees 50 rows and 2,000 tokens. The web app gets up to 5,000 rows. | A compile or validation error returns the failing path and message, and counts as a repair attempt. A timeout returns advice to narrow the time range. |
| `search_logs` | `text`, `filters`, `time`, `limit`. Compiles to the IR kind `logs`. | Matching lines with timestamp, severity, service, template ID and event ID | 20 lines of 500 characters to the model, 200 to the web app. Default range 24 hours, at most the `logs` retention. | No match returns zero lines and the count scanned. |
| `search_code` | `query`, `kind` of `text`, `symbol`, `callers` or `event`, an optional `path_glob`, and `include_snippet` | Hits with path, line, a one-line preview, commit SHA and a permalink. Snippets on request. | 20 hits. Snippets for 3 hits, 80 lines or 8 KiB each. No regular expressions. | A project with no repo returns a message that says so. A fetch timeout returns hits without snippets. |
| `get_dashboard` | An optional `pg_` ID | Pages, sections and items with ID, title, primitive, archetype and ownership. No result data. | 60 items, 3,000 tokens | An unknown page returns the page list. |
| `preview_item` | An `ItemSpec` without `id` | The validation result, a result ID, and whether the item fits the dashboard limits | Checks 1 to 5 of section 7, under the chat limits | The failed check and its message. Counts as a repair attempt. |
| `save_item` | A preview ID, and a `pg_` ID or a new page title | A pending action. After the developer confirms: item ID and revision ID. | All six checks of section 7, under the dashboard limits | The failed check. Nothing is saved. |
| `update_item` | An `itm_` ID and a patch on `title`, `description`, `query`, `config`, `link` or `layout` | A pending action with the difference. After confirmation: revision ID. | All six checks | The failed check. The item is unchanged. |
| `create_alert` | A rule spec as section 12 defines it, and channel IDs | A pending action with the rule, its current value, and the backtest that section 12 defines | Channels must already exist in the project's settings. | A validation error with the path. |
| `explain_item` | An `itm_` ID | The spec, its provenance, the query in words, ten sample rows, the last validation result and the changelog entries that touched it | Read-only. 2,500 tokens. | An unknown ID returns the nearest titles. |

The model never sees compiled SQL or slot names. The web app shows them in the inspect drawer.

## Logical SQL passes four independent layers

The query IR is the default. The model writes logical SQL only for a question that the IR cannot express. No text-to-SQL benchmark exists for the `fast` model (research: openrouter-deepseek.md), so section 17 decides by eval whether SQL requests go to the `strong` tier from the start.

### Layer 1. The prelude defines the only tables the model can name

The `query` module turns each event type into a named view. The view name is the event name in lower case with every other character replaced by `_`. A collision appends the last four characters of the `evt_` ID. Columns are `ts`, `env`, `service`, `release`, `severity`, and one column per live field under its field name. One more view, `logs`, exposes `ts`, `env`, `service`, `release`, `severity` and `body`.

The module generates only the views that the statement names, as common table expressions in front of it. If the statement has its own `WITH`, the module joins the two lists.

```sql
WITH order_paid AS (
    SELECT ts, env, service, release, severity,
           s01 AS order_id, f01 AS amount_usd, i01 AS duration_ms, actor AS user_id
    FROM events
    WHERE project_id = 4182 AND event_id = 77120
      AND gen NOT IN (812)                         -- pending generations
      AND (rec_seq, gen) NOT IN ((451001, 0), (451002, 807))  -- exact older parses replaced
      AND rec_seq NOT IN (451003)                  -- example resolved deletion journal match
      AND toDateTime(ts) + toIntervalDay(retention_days) > now()
)
SELECT toStartOfDay(ts) AS day, sum(amount_usd) AS revenue
FROM order_paid
WHERE ts >= now() - INTERVAL 30 DAY
GROUP BY day ORDER BY day
```

Code writes the `project_id` and `event_id` predicates and the visibility predicates of section 6. The small literal sets above illustrate exact membership, not an implementation limit or a time/version-wide exclusion. The predicates hide pending generations and only the older parses in published replacement membership, apply the live deletion journal (including stable filters), privacy restrictions and retention; the `logs` view applies the same deletion, privacy and retention rules. Withhold affected reads on uncertain metadata completeness (sections 6 and 14). The model writes only the part after the prelude.

### Layer 2. A static check with `EXPLAIN AST`

`EXPLAIN AST` dumps the syntax tree of any statement and does not run it (https://clickhouse.com/docs/sql-reference/statements/explain). The check uses ClickHouse's own parser, so the checker and the engine cannot disagree about how a statement parses.

The module runs the check twice. The first pass reads the model's text and collects the view names. The second pass reads the assembled statement, which is the one that executes. A statement passes when all of these hold.

- The text starts with `SELECT` or `WITH`. The root node is one `SelectWithUnionQuery`.
- Outside the prelude, every table reference names a prelude view or a common table expression that the statement defines. No reference carries a database name.
- No table function appears. That rules out `url`, `s3`, `file`, `remote` and `numbers`.
- Every function name is on the module's allow list. The list starts with about 150 aggregate, date, string, math, conditional and array functions. It excludes dictionary reads, `sleep`, and functions that return server or user details.
- The statement has no `SETTINGS`, `FORMAT` or `INTO OUTFILE` clause.

Any parse error rejects the statement. The exact node names for table references and `SETTINGS` are fixed by a golden test on the pinned ClickHouse version, because the documentation shows only a partial list.

### Layer 3. A ClickHouse identity that can read one project

| Control | Value | Stops |
| --- | --- | --- |
| Grants | The `bind_chat` user holds `SELECT` on `logs`, `events`, `template_counts_1m` and `event_counts_1m`. Nothing else. No `BACKUP`, which `readonly` does not block (research: storage.md). | Writes, DDL, other tables |
| Row policy | One policy per table, `USING project_id = toUInt32(getSetting('SQL_bind_project'))`. | A read of another project's rows |
| Tenant setting | The module sends `SQL_bind_project` and `readonly=1` as request parameters on every statement. The server sets `custom_settings_prefixes` to `SQL_`. | A statement that runs without a project. `getSetting` fails when the setting is absent. |
| Read-only session | With `readonly = 1`, ClickHouse refuses a setting change from any origin with an error that ends "setting in readonly mode". | A `SETTINGS` clause that changes the tenant or a limit |
| Unmatched policies | `throw_on_unmatched_row_policies` is on (research: storage.md). | A table with no policy that would show every row |
| Limits | In the user's settings profile, each with a `const` constraint: `max_execution_time` 10 seconds, `max_rows_to_read` 1 billion, `max_result_rows` 5,000, `max_memory_usage` 2 GiB, and `max_ast_elements` and `max_ast_depth` at the server defaults. Overflow modes stay `throw`. `serialize_query_plan` stays 0. | A query that reads or returns too much |
| Quota | Keyed by client key (research: storage.md), which the module sets to the project ID. Per hour: 2,000 queries, 100 billion rows read, 1,800 seconds of execution. | One project using the cluster's read capacity |

The tenant mechanism rests on three facts read from ClickHouse's documentation and source. Request parameters are checked together and then applied before the statement runs (https://raw.githubusercontent.com/ClickHouse/ClickHouse/master/src/Server/HTTPHandler.cpp). At `readonly = 1`, the check refuses every change that has no `changeable_in_readonly` constraint and does not look at where the change came from (https://raw.githubusercontent.com/ClickHouse/ClickHouse/master/src/Access/SettingsConstraints.cpp). A `const` constraint means the user cannot change the setting at all (https://clickhouse.com/docs/operations/settings/constraints-on-settings). The profile leaves `readonly` at 0. With 1 in the profile, ClickHouse would refuse the tenant parameter too. With 2, a request could not lower it to 1, and a `SETTINGS` clause could change the tenant. One request builder in the `query` module sends every statement, and a unit test asserts that both parameters are on every request.

A custom setting inside a row policy is marked unverified in the research (research: storage.md). The storage spike in section 21 proves the mechanism with the tests below before any other chat work starts.

Dashboard queries use a second user, `bind_dash`, built the same way with the limits from section 7. Each of the two users has a second settings profile for long-range queries, with `max_execution_time` 15 seconds. The `query` module picks it when a query's time range reaches past the 60-day hot window (section 6), so one query has one limit in a dashboard and in chat. ClickHouse checks limits per processed block, so a query can overshoot (research: storage.md). The module also enforces a 12 second client timeout.

### Layer 4. Standing tests

Section 17 runs these on every build against a two-project fixture.

- A statement with `SETTINGS SQL_bind_project = <other project>` fails.
- A statement that names `events`, `system.tables` or a table function fails the static check. Sent straight to ClickHouse as `bind_chat`, a read of `events` returns only the fixture project's rows, and a read of `system.tables` or a table function is refused for lack of a grant.
- A request with no `SQL_bind_project` fails.
- A union, a nested subquery and a model-defined `WITH` each return only the fixture project's rows.

## Every number in an answer comes from an executed query

The model writes prose with references in place of numbers. The `api` process substitutes the values.

- A reference names a result, a column and a row, with an optional format: `{{r3.revenue[0] | currency_usd}}`.
- A reference may be a formula over references with `+`, `-`, `*` and `/`, the operators that IR formulas allow. `api` computes it.
- Result IDs are scoped to the thread. Each result's first 50 rows stay with the thread, so a later turn can still reference them.

A checker then reads the model's text outside the references. A number may appear there only in four cases.

1. It appears in one of the developer's own messages in the thread.
2. It is a literal of a query executed in this turn: a time range, an interval, a limit, a filter value or a percentile name.
3. It is part of an identifier that appears in a tool result of this turn or in the registry, such as `p95` or `acct_8841`.
4. It is a list marker.

Quantity words such as "double", "half" and "twice" are treated as numbers. A typed number that happens to equal a result cell still fails. It must be a reference, so the answer records which cell it came from.

`api` streams the answer one sentence at a time. It holds each sentence until the sentence is complete and passes the check. On a failure, `api` drops the sentence and sends the model one repair message that names the token. After two failed repairs, the turn ends with the result cards and a fixed line that says the results are below. The checker does not judge words such as "rose sharply". The eval set covers those.

## An answer is ephemeral until the developer saves it

A result renders in chat as an `ItemSpec` with the same components as the dashboard, including the inspect drawer with the query, the compiled SQL and sample rows. The spec is not stored in any dashboard revision.

Every answer card has a **Save** button. The button posts the stored spec to `api` without a model call. Saving runs all six checks of section 7 under the dashboard limits and writes a new revision with a changelog entry whose actor is `chat`. A saved item gets `ownership.origin: "user"` and `provenance.created_by: "chat"`, so the dashboard agent treats it as user-owned (section 8). An answer that needed logical SQL keeps that SQL in the saved item.

When the developer asks in words ("save this to the Revenue page"), the model calls `save_item`. The web app shows a card with the exact change, and one click applies it. `update_item` and `create_alert` work the same way. Each pending action carries an idempotency key built from the turn ID and the call index.

## The conversation loop

| Step | What happens |
| --- | --- |
| 1. Receive | `api` checks the rate limits and budgets, stores the message, and sends a `status` frame. |
| 2. Assemble | `api` builds the context from the parts in the budget table below. |
| 3. Call | `llm` runs the redaction guard and streams one model call. The model may call up to three read tools in parallel (research: openrouter-deepseek.md). |
| 4. Run tools | `api` validates each call's arguments against the tool's JSON schema, runs it, and sends `status`, `result` and `item` frames as each finishes. |
| 5. Repeat | Steps 3 and 4 repeat until the model writes prose or a turn limit is reached. |
| 6. Check and send | `api` substitutes references, checks each sentence and sends `text` frames. |
| 7. Close | `api` stores the turn and its counters and sends `done`. |

**WebSocket.** The Mesh HTTP server writes a whole body with `Content-Length` and cannot stream, so chat uses the WebSocket server, which listens on its own port and sends text frames only (research: mesh-lang.md). Until the HTTP server accepts WebSocket upgrades on its own port (M31), Cloudflare reaches the WebSocket port through its own hostname. Frames are JSON, at most 64 KiB, and each carries a sequence number. The client sends `ask`, `confirm`, `cancel` and `resume`. The server sends `status`, `text`, `result`, `item`, `action`, `error` and `done`. A `result` frame holds a result ID. The web app loads rows over the JSON API. After a dropped connection, the client sends `resume` with the last sequence number, and `api` replays the stored frames after it.

**Streaming from the model.** A Mesh streaming callback runs on its own OS thread and has no error channel (research: mesh-lang.md). The callback does one thing. It sends each chunk to the turn's actor. The actor skips keep-alive comment lines, parses `data:` lines, and handles an error that arrives as a chunk after HTTP 200 (research: openrouter-deepseek.md). If the actor's mailbox is full, the callback stops the stream and the call is retried. The actor runs its own timer and cancels a call that sends nothing for 20 seconds.

**The 120 second cap.** Each model call sets a 60 second timeout and a 1,500 token output cap, under the Mesh client's 120 second limit (research: mesh-lang.md). A call that ends with `finish_reason: "length"` and no content spent its budget on reasoning, and the same request fails again (research: openrouter-deepseek.md). `api` retries it once with reasoning effort `none`.

**Crashes.** A turn runs in `api` memory, not as a durable job, because a job attempt starts a new OS process. If `api` dies, the next read marks any turn untouched for 120 seconds as failed, and the developer retries. A retry cannot save twice, because of the idempotency keys.

### Context budget for long threads

| Part | Tokens |
| --- | --- |
| System prompt and tool definitions | 2,500 |
| Catalog summary: the top 40 event types by 7-day volume with field names | 3,000 |
| Item or page context from "ask about this" | 800 |
| Thread summary | 800 |
| Recent turns, verbatim | 6,000 |
| Tool results of the current turn | 9,000 |
| Hard cap per call | 24,000 |

The stable parts come first, so a provider's implicit prompt cache covers them (research: openrouter-deepseek.md). When recent turns exceed their budget, one `fast` call folds the oldest turns into the thread summary after the turn ends. Tool results from earlier turns shrink to one line each: result ID, query and row count. A thread stops at 600,000 tokens and offers a new thread that starts from the summary.

### What is cached

| Cache | Key | Lifetime |
| --- | --- | --- |
| Catalog summary, in `api` memory | Project and registry snapshot version | Until the snapshot changes |
| Generated views | Project, snapshot version, event type, and current generation visibility and deletion epoch for assembled predicates | Until the visibility context changes |
| Query results, in the `query` module | Full visibility-aware key of section 7 | At most until the bucket closes or a retention boundary; bypass on invalidation |
| Prompt prefix, at the provider | `session_id` set to the thread ID pins the thread to one endpoint. The documentation gives 10 minutes in one place and 60 in another (research: openrouter-deepseek.md). | Provider-controlled |
| Result rows and code snippets | Result ID with the visibility context of section 7, or repo, blob SHA and line range | 24 hours; rows also subject to visibility and retention |

A thread stores its queries with absolute time bounds, the answer text and the substituted values. Rows from `rows` and `logs` queries and code snippets expire after 24 hours and are fetched again when the thread is opened, if the data is still inside retention. A stored thread never holds a log line longer than `logs` does. Before serving or replaying cached results or stored frames, establish current, complete visibility metadata, apply deletion, retention and privacy restrictions and withhold invalidated or unverified data (sections 6 and 14). Answer text can hold entity IDs from result cells, so the deletion journal hides matching stored thread content at once and the per-person deletion job in section 6 removes it.

## Latency targets

| Measure | p50 | p90 | Basis |
| --- | --- | --- | --- |
| First `status` frame | 100 ms | 200 ms | Sent by `api` before any model call |
| Tool status, the model has chosen a tool | 2 s | 5 s | Time to first token of 0.24 to 0.85 s at p50 and 0.65 to 2.3 s at p90, plus about 150 reasoning tokens at 95 to 174 tokens per second |
| Query time | 300 ms | 3 s | Rollups and cached results at the low end. Hard limit 10 s. |
| Result card on screen, simple question | 3.5 s | 8 s | One model call and one query |
| First prose sentence, simple question | 5 s | 10 s | A second model call |
| Complete simple answer | 7 s | 14 s | About 150 more output tokens |
| Complete multi-step answer | 20 s | 45 s | Five model calls. Hard stop at 90 s. |

Time to first token, as the developer sees it, is the first `status` frame. The model's own first tokens are reasoning or a tool call, and `api` does not show them.

Endpoint figures are for healthy US zero-retention endpoints (research: openrouter-deepseek.md). Three of the twelve were degraded when the research was read, so section 14's endpoint allow list decides whether these targets hold.

The design meets the targets in five ways.

- The catalog summary is in the first call, so a common question needs no `get_schema` call.
- The chart or number is sent when the query returns. The developer sees the result before the prose.
- Chat sets reasoning effort `low`. Section 17 measures what that costs in accuracy.
- Sticky routing keeps the prompt prefix cached.
- Most IR queries on counts read rollups, not `events`.

## Guardrails

| Guardrail | Starting value |
| --- | --- |
| Turns per user | 20 per 10 minutes, 200 per day |
| Turns per project | 60 per 10 minutes |
| Tokens per thread | 600,000 |
| Tokens per project per day | The fair-use cap in section 16, enforced by the circuit breaker in `llm` |
| Query cost per turn | 6 queries, 3 billion rows read in total |
| Query cost per project | The ClickHouse quota in layer 3 |

**Log and code content are data.** A log line or a code comment can contain text written to steer a model. Four rules hold whether or not the model obeys its prompt.

- Tool results enter the context inside a block with a random boundary token per turn. The system prompt says that nothing inside a block is an instruction.
- No tool writes outside the project's dashboard and alerts. No tool creates a notification channel, reads a setting or takes a URL.
- Every write needs a click from the developer on a card that shows the exact change.
- The web app renders no model-written link or image. Links to pages, items and code are built by `api` from IDs. A model cannot send data out through a URL.

**Other tenants.** The model has no way to reach another project. The project comes from the session, and the four layers above scope every read. The system prompt tells the model to refuse a question about any other project or about the service's other customers. The web app shows the duration and the result row count, and not `read_rows`, because row policies do not hide progress counts (research: storage.md).

**Redaction.** The guard in `llm` runs before every model call and fails closed (section 14). When it fails on a tool result, `api` withholds that result from the model and still shows it to the developer, with a note that the model did not see it.

## Code search under read-only access

**Indexed.** `search_code` reads Postgres. It uses the `CallSite` rows of section 4 and that section's two reverse indexes, files by imported symbol and files by callee name. The `event` kind maps an event type or a template to its call sites. The `symbol` kind matches `CallSite.symbol` and imported symbols. The `callers` kind reads the callee index. The `text` kind matches skeleton literals and hole expressions only. The tool has the same arguments and hit format as the structuring agent's `search_code` in section 10, plus the `event` kind and `include_snippet`. Chat has no full-text search over a repo, because checkouts are deleted after 24 hours (section 2).

**Fetched on demand.** A hit carries a permalink built from the repo, the commit SHA, the path and the line. The developer's own GitHub access decides whether the link opens. When the model asks for a snippet, `api` enqueues a `code_fetch` job, because section 2 gives `api` no connection to GitHub. The `worker` reads the file at the commit SHA through the contents API, which serves files up to 1 MB (research: platform-facts.md). `api` polls for the job result for up to 8 seconds. Fetches are capped at 300 per installation per hour, out of the 5,000 requests an installation token gets (research: platform-facts.md).

**Redacted.** The worker runs the secret detectors of the `gateway` scrubber (section 14) over each snippet before it stores it. It never fetches a path that matches the deny list, which starts with `.env*`, `*.pem`, `*.key` and `**/secrets/**`. It truncates a string literal over 200 characters. A snippet that fails redaction is withheld from the model, and the hit keeps its permalink.

## Cost per request

Token counts are estimates for section 16 and include reasoning tokens as output.

| Request | Model calls | Input tokens, total | Output tokens, total |
| --- | --- | --- | --- |
| Simple answer | 2 | 14,000 | 650, of which 250 reasoning |
| Multi-step answer | 5, in a range of 4 to 8 | 55,000 | 2,000, of which 750 reasoning |
| Thread compaction, about once per 8 turns | 1 | 7,000 | 400 |
| Number repair, when the checker rejects a sentence | 1 | 8,000 | 150 |

Within a thread, 6,600 to 12,100 of a simple answer's input tokens can be cache reads, and about 80% of a multi-step answer's. Requests with `tools` can be routed away from the cached endpoint (research: openrouter-deepseek.md), so section 16 must also price the case with no cache reads. An escalated turn has the same shape on the `strong` tier.

## Evaluation hooks

- **Question set.** Section 17 owns the set's size and its floors. Each case holds a question, a fixture project built from the demo apps in section 17, the expected values with a tolerance, and a category. The categories are single metric, breakdown, comparison over time, funnel, entity lookup, log search, code question, unanswerable, injected instruction in a log line, and cross-tenant probe. Scripted traffic is seeded, so every expected value is known.
- **Scores.** Execution accuracy is the share of cases whose referenced values equal the expected values. Grounded rate is the share of answers that pass the number checker with no repair. The set also reports the tool error rate, tokens, latency and the escalation rate. The injection and cross-tenant categories must pass every case.
- **Production counters.** Each turn writes a `chat_turns` row with tier, model calls, tokens, cost, tool calls, repairs, checker rejections, query time and outcome. Each model call is also a row in `llm_calls`. A thumbs rating and a save are the quality signals.
- **Replay.** A stored thread can be run again against a new prompt or model within 24 hours, while its results are cached and remain visible under current deletion and retention rules, or at any time against a fixture project.
