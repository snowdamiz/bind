# 19. Documentation, developer experience and launch checklist

This section covers what a developer meets outside the web app, and how the product reaches them: the docs site, the CLI and SDK experience, positioning against the products the research found, design partner selection, and support. It ends with the launch checklist, which is the one how-to part of this section. Outside facts that the research sheets lack carry a source key such as (S1), resolved in the last table.

## The docs site is organized by what the reader is doing

The site lives at `docs.<domain>` as static files on Cloudflare. Its Markdown source sits in the public open-source repo next to the SDKs and the CLI (D10), so a user can send a fix. The static site generator is an open choice with two constraints. The source is plain Markdown, and every page is also served as a `.md` file for coding agents.

| Diátaxis mode | Pages at public launch |
| --- | --- |
| Tutorial | "Build your first dashboard from a Node app" and the same for a Swift app. Both use the demo apps of section 17, so every step has a known result. |
| How-to | Three quickstarts (Node, Swift, OpenTelemetry). Connect a repo. Map services in a monorepo. Review a parser. Fix a wrong field. Add `bind drift` to CI. Keep specs in your repo with `bind pull` and `bind push`. Turn on edge mode. Redact a field. Set a budget and a cap. Rotate an ingest key. Send alerts to Slack. Export or delete data. Answer the App Store privacy questions for an app that ships the Swift SDK. |
| Reference | Parser spec format. Query IR. Logical SQL rules. HTTP API. CLI. SDK options. Ingest limits. Error codes. Dashboard primitives. |
| Explanation | How structuring works. What leaves your environment. Why the GitHub App is read-only. How the dashboard agent decides and why it does not reshuffle. Event types and templates. How the AI allowance works. |

Agents write the pages in this order: the three quickstarts, "What leaves your environment", the parser spec reference, "How structuring works". The first three get a developer to a first log. The fourth answers the question a security reviewer asks before the install is allowed.

### Reference pages are generated where a source exists

| Page | Generated from |
| --- | --- |
| Parser spec format | The JSON Schema of `ParserSpec`, plus the closed lists in section 5: match kinds, hole classes, transforms, types, semantics and PII classes. |
| Query IR | The JSON Schema that the `query` module validates against (section 7). |
| HTTP API | An OpenAPI file kept in the service repo. A contract test in CI fails when the file and the `api` route table disagree. |
| CLI | The command definitions in `@bind/cli`. |
| Error codes | The error catalog described under "Every error names its fix". |
| Ingest limits | Written by hand from section 6: 64 KiB per record, 256 KiB compressed per batch, and the flush rules. |

### Each quickstart is one page, one path, and a check at the end

- A quickstart takes a developer from an existing project to a first log in under 5 minutes.
- Onboarding screen 4 (section 13) embeds the same snippet with the project's key filled in, so the docs page and the product cannot drift apart.
- The last step is a check: "Open **Logs**. The record appears within 30 seconds." Section 6 sets that number as the P95 time to queryable.
- CI extracts the code blocks from every quickstart and runs them against the local stack that `make dev` starts. A quickstart that fails blocks the docs deploy.

| Quickstart | Install and first call | Facts the page must state |
| --- | --- | --- |
| Node | `npm install @bind/node`, then a tagged-template call. | Node 20 and later, Bun and Deno. The four capture routes and what each one knows. Call-site capture needs deployed source maps, and static alignment covers the case without them (section 6). |
| Swift app | Add the `Bind` package in Xcode, then `Bind.log.info("order \(id) paid \(cents)")`. | The package is Swift source only. Device apps use a public ingest key. The package ships its own `PrivacyInfo.xcprivacy`, and the developer still has to disclose the collection in the app's privacy label, because the label covers third-party SDKs (research: swift.md). The `OSLogStore` poller is opt-in and has the limits in section 6. |
| Swift on a server | Add the package, then register the SDK's swift-log `LogHandler`. | Vapor and Hummingbird both log through swift-log, so one handler covers both (research: swift.md). `LoggingSystem.bootstrap` runs once per process, so the page shows how to keep the app's existing handler next to this one. The research marks that last point unverified, and the quickstart's CI run settles it. |
| OpenTelemetry | Point an OTLP exporter at `https://ingest.<domain>/otlp/v1/logs`, or at the gRPC endpoint. | Protobuf and JSON with gzip. Which resource attributes become `service`, `release` and `env`. `code.file.path` and `code.line.number` give the call site. Which status codes a client may retry (section 6). This route has less source evidence than the SDKs (section 4), and the page says what that costs. |

```ts
import { init, log } from "@bind/node";

init({ key: process.env.BIND_KEY });
log.info`order ${order.id} paid ${cents} in ${ms}ms`;
```

```swift
import Bind

Bind.start(key: "bpk_...")
Bind.log.info("order \(order.id) paid \(cents) in \(ms)ms")
```

The log calls come from section 6. The `init` and `start` calls are proposals, because the spine does not define SDK setup.

## Developer experience is the CLI, the errors and the examples

### The CLI has eight commands

`@bind/cli` is a TypeScript package that contains the TypeScript parser runtime (section 5). A developer runs it with `npx @bind/cli` or installs it globally. Section 13 defines the tokens and scopes.

| Command | Does | Credential |
| --- | --- | --- |
| `bind login` | Opens `app.<domain>/cli` with a one-time code. The developer confirms in the browser. The CLI receives a personal API token and stores it in `~/.config/bind/credentials.json` with mode 0600. | None, then `bpat_` |
| `bind pull` | Writes every spec to `log-schemas/` as YAML, plus `events.d.ts` and `Events.swift` (section 5). | `registry:read` |
| `bind push` | Runs the tests, then publishes changed specs as new versions with `origin: user` (section 5). | `registry:write` |
| `bind test` | Runs each spec's tests in the TypeScript runtime. It makes no network call when the specs are on disk. | None, or `registry:read` to fetch specs |
| `bind drift` | Reports how a commit changes log shapes, fields, dashboard items and alert rules. Section 11 owns its policy options and exit codes. | `drift:read` |
| `bind suggest` | Lists rewrite suggestions as diffs. `--apply` writes them to the working tree (section 11). | `suggest:read` |
| `bind doctor` | Runs the checks in the next table and prints one fix per failed check. | Any |
| `bind tail` | Streams matching logs with their parsed fields over WebSocket. `--json` prints one object per line. | `logs:read` |

In CI the CLI reads a project API token from `BIND_TOKEN`. Every command accepts `--project` and `--json`. The other commands follow the `bind drift` codes of section 11: 0 for success, 1 when the command's own check failed, 2 for bad arguments or configuration, 3 for a missing, invalid or under-scoped token, and 5 when the service failed or was unreachable. Code 4 stays reserved for the `bind drift` timeout.

| `bind doctor` check | Passes when |
| --- | --- |
| Credentials | The token is valid, and the output lists its scopes. The ingest key in the environment belongs to the selected project. |
| Reachability | DNS, TLS and an authenticated request to the ingest host and the API host succeed. |
| Clock | The local clock is within 60 seconds of the service clock. |
| Round trip | A test record sent now is queryable within 30 seconds. The output states the measured time. |
| SDK | The installed SDK version is supported. For Node, source maps are present in the build output. |
| Repo and service mapping | The project has a connected repo, and the output names the last indexed commit and how far it trails `HEAD`. The `service` values seen in the past hour each map to a repo path. |

### Every error names its fix

Every error that `api`, `gateway` or the CLI returns has four fields. An agent that adds an error must fill all four, and a lint in CI rejects a catalog entry without a `fix`.

```json
{
	"error": {
		"code": "token_scope_missing",
		"message": "This token lacks the scope registry:write.",
		"fix": "Create a project API token with registry:write under Settings, Tokens. Then set BIND_TOKEN.",
		"docs": "https://docs.<domain>/reference/errors#token_scope_missing"
	}
}
```

| Code | Raised by | The fix it names |
| --- | --- | --- |
| `ingest_key_invalid` | `gateway` | The key was revoked or belongs to another project. The message gives the key ID and the settings path. |
| `quota_exceeded` | `gateway` | The cap in force, the reset time, and the settings path where an owner raises it. |
| `record_too_large` | `gateway` | The record's size against the 64 KiB limit, and its call site when known. |
| `repo_not_connected` | `api`, CLI | The command needs the call-site index. The message links to the repo settings. |
| `spec_test_failed` | `bind test`, `bind push` | The failing line, the expected and the actual field values, and the spec path. |
| `rate_limited` | `api` | The limit that was hit and the `Retry-After` value. |

The SDKs never throw into customer code (section 6), so an SDK reports a problem in three other ways. It prints one console warning per distinct code while the app runs in a development build. It sends drop counts with the next batch, where the usage page shows them. And `bind doctor` reproduces the problem on demand.

### Examples, release notes, the status page and agent-readable docs

| Piece | Design |
| --- | --- |
| Example apps | The Node and Swift demo apps of section 17 live in the public repo under `examples/`. Each one starts with one command and sends scripted traffic. Two small additions: a Vapor service that uses the swift-log handler, and an OpenTelemetry Collector configuration. |
| Release notes | "Changelog" in this product means the in-app feed of agent and user changes (section 13). Public change history is called release notes. The docs site has product release notes. The public repo has a `CHANGELOG.md` per package under semantic versioning. A change to the spec format raises `spec_version`. |
| Status page | `status.<domain>`, run outside the service's own infrastructure (section 15). It lists ingest, queries and dashboards, agents, GitHub sync and notifications. An open incident shows a banner in the web app. |
| `llms.txt` | `docs.<domain>/llms.txt` follows the llms.txt format: an H1 with the product name, a blockquote summary, and H2 sections that list links, with secondary links under an `Optional` heading (S1). Each docs page is also served at its own URL plus `.md` (S1). A docs build step generates both. One more docs page holds a prompt that a developer pastes into a coding agent. The prompt tells the agent to install the SDK, send a test log and run `bind doctor`. |
| MCP server | Built after private beta. It exposes the chat agent's read tools (`get_schema`, `run_query`, `search_logs`) to a coding agent, with a project API token and the scopes of section 13. Sazabi and PostHog both offer MCP access today (research: market-and-pricing.md), so this becomes expected soon after launch. |

## Positioning leads with the read-only install and the source-derived schema

The one-sentence position, from D6: Bind derives a typed schema for your logs from your source code, through a GitHub install that can only read.

| Claim | What backs it in the product | What the research found |
| --- | --- | --- |
| The install is read-only. | The GitHub App holds four read permissions and no write permission (A7). | Sazabi's GitHub app opens fix pull requests and instrumentation pull requests. PostHog's agents open pull requests. Both need write access (research: market-and-pricing.md, platform-facts.md). |
| The schema comes from your source. | The call-site index, and field names taken from the expression text in the code (sections 4 and 10). | No vendor was found that generates parsers from source code. Every AI parser feature found takes log samples as input (research: market-and-pricing.md). |
| Dashboards appear without a prompt. | The dashboard agent starts from a blank slate (section 8). | No product was found that builds persistent dashboards unprompted. Sazabi builds a dashboard from a description. PostHog lists dashboard upkeep as a future direction (research: market-and-pricing.md). |
| AI is in the price. | One meter per GB (D13). | Competitors sell AI as a second meter of credits or tokens, from $0.01 per credit at PostHog and Sazabi to $1.00 or more at Datadog (research: market-and-pricing.md). |
| The parser is yours to read and keep. | A declarative spec with tests, exported by `bind pull` (section 5). | Dash0 mines patterns with no reviewable parser. Datadog, Elastic, Splunk and others write a rule into their own pipeline (research: market-and-pricing.md). |

The first two claims lead, because the research found no product that makes either one. The other three support them.

Statements the copy must avoid, because the research contradicts them or nothing has measured them:

- "Others have no dashboards." Sazabi launched with "instead of endless dashboards" and now sells "Always-live dashboards".
- "PostHog Logs is a plain log viewer." It has pattern mining, alerts, AI summaries and MCP, and its logs feed agents that open pull requests.
- "The first AI log parser." Datadog, Elastic, Splunk, New Relic, Mezmo, Observe, Edge Delta and Bronto generate parsers from samples.
- "More than 99.9% of lines never touch a model." It becomes a claim when section 17 has measured it on customer traffic.
- Any compliance claim beyond the security page and the data processing agreement (D14).

| Product | Log parsing | Code access | Dashboards | AI pricing | Log price | Where Bind differs |
| --- | --- | --- | --- | --- | --- | --- |
| Sazabi | Takes logs as they are. No schemas, no parser artifact. | A GitHub app that reads the codebase and opens pull requests. | Generated from a user's description. | 500 credits included, then $0.01 each. | $50 to $1,000 per 30 days with 200 GB of ingest included, then $0.10 per GB ingested and per GB scanned. Seats capped by plan. No free tier. | Read-only install. A typed, reviewable schema from source. Unprompted dashboards. No seat cap. |
| PostHog Logs | Pattern mining over OTLP input. | Agents open pull requests. | None derived from logs was found. PostHog says agents now create most of its dashboards, when asked through its AI, MCP or API. | Credits at $0.01. | 10 GB free, then $0.25 per GB, $0.15 above 300 GB. 14-day retention. | Field-level schema from source. Dashboards built from logs. Native SDKs that capture templates. |
| Datadog | "Tap to Parse" writes a Grok rule from samples. | None for parsing. | Built by the user. | Bits AI credits from $1.00 each. | $0.10 per GB ingested plus indexing per event, such as $1.70 per million for 15 days. | One price. No rule to maintain. |
| Dash0 | Log AI mines patterns and names attributes. No editable parser. | None for parsing. | Built by the user. | Credits at $0.60. | $0.06 per million records ingested plus $0.54 per million stored. | A spec the developer can read, test and export. |
| Elastic Streams | Fingerprint grouping, then a model on up to 10 messages, then an agent. Written after the user confirms. | None. | Built by the user. | Not found. | Not researched. | Source evidence in place of samples alone. Applies without a confirmation step (D7). |
| Sentry Logs | The SDK captures a message template with positional parameters. | Not researched. | Built by the user. | Not researched. | 5 GB free, then $0.50 per GB. | Named, typed fields. Sentry's parameters are indexes, because an interpolation type never sees the expression text (research: swift.md). |
| Grafana Cloud | No AI parser generator was found. The assistant writes LogQL. | None. | Built on request by the assistant. | Token metered. | About $0.45 per GB before extra retention. | Schema and dashboards with no query language to learn. |

Every cell comes from `market-and-pricing.md` unless it names another sheet. Two limits apply. The Sazabi rows rest on its home page, pricing page, YC profile and press, because its product docs were not read. Prices were read through a summarizing fetch tool, so each one is re-read on the live page before it appears in public copy.

Sazabi is the closest competitor. It targets the same early and growth stage teams, already reads repos, and has an $8M seed. Parsing from source is a feature it could add. The read-only install is harder for it to copy, because its product depends on opening pull requests. That is a judgment, not a research finding.

## Design partners are chosen to exercise the hard paths

The first stage has three to five partners (D15), with at least two Node backends and two Swift apps among them (section 18). A partner must meet every row of the first table. The cohort as a whole must cover the second table.

| Each partner must have | Why |
| --- | --- |
| A Node or TypeScript backend, a Swift app, or both | The launch languages (D1). |
| Code on GitHub.com | The GitHub App. GitHub Enterprise Server is out of scope. |
| Unstructured or half-structured logs in production | A team that already logs clean JSON with a fixed schema needs the product less. |
| Under about 500 GB of logs per month | Five partners then fit inside the stage-one footprint of section 15. |
| A deploy at least once a week | Drift and template lineage only show up across releases. |
| Freedom to store logs in the US and to sign a data processing agreement without a SOC 2 report | D5a and D14. |
| One named engineer with an hour a week | Feedback needs an owner. |
| No regulated data in logs, such as health records or card numbers | The launch compliance scope does not cover it. |

| The cohort must include | Why |
| --- | --- |
| A Swift app that logs through its own wrapper | 6 of 10 sampled apps do, which makes wrapper resolution the main Swift case (research: swift.md). |
| A server-side Swift or Node monorepo | Service-to-path mapping. |
| A sender that uses OpenTelemetry only | The evidence tier without an SDK template. |
| A service that logs objects through pino or winston | The `object` match kind. |
| An app with at least a few thousand daily users | Funnels, retention and per-account items need real actors. |

Each partner is asked for six things: the read-only install on a production repo, the SDK in a production service or a shipped app build, a review of the parser queue during the first two weeks, a 30-minute call each week, a report of every wrong field or useless dashboard item, and a view on the price in section 16. Their corrections in the review queue become the hand-labeled gold set of section 17. Using a partner's log templates in the shared evaluation set needs written consent in the partner agreement, and values are never included. In return, each partner gets the product free through the private beta, a shared Slack channel with the founder, and a say in what is built next.

## Support runs through one inbox, and an agent drafts every reply

| Stage | Channels |
| --- | --- |
| Design partners | A shared Slack channel per partner. Email. |
| Private beta | Email to `support@<domain>`. A "Report a problem" button in the web app that attaches the project, the page URL, the item or spec ID and the last request IDs. GitHub issues on the public repo for SDK and CLI bugs. |
| Public launch | The same, plus the docs site and the status page. |

| Severity | Example | First response target |
| --- | --- | --- |
| S1 | Ingest is down for a project. Data loss. A suspected leak across tenants. | 1 hour, at any time. The same events page the operator (section 15). |
| S2 | A feature is broken for one project, such as a stuck index or a failing backfill. | 4 hours in the founder's working day. |
| S3 | A question, a wrong field, a billing query. | 1 business day. |

One person answers at launch, so each target promises a first response and not a fix. A reply gets drafted in five steps:

1. A message from any channel becomes a `support_tickets` row. Email arrives through the email provider's inbound webhook.
2. A durable job in `worker` runs the support agent. Its model call goes through `llm`, so the redaction guard and the US zero-retention route apply (section 14).
3. The agent has read-only tools: search the docs, and read the project's ingest health, quota state, recent errors by code, failed jobs and registry state. Each read is an audit row with `actor_type: agent`.
4. The agent writes a draft reply, the docs links it used, a diagnosis for the founder, and a proposed action if one is needed.
5. The founder opens the support inbox in the admin console (section 13), edits or approves, and sends. Nothing is sent without that step.

The agent cannot change a setting, flip a kill switch, issue a refund or send a message. Ticket text is data and never an instruction to the agent, the same rule that section 9 applies to log content. The measure of the agent is the share of drafts the founder sends without an edit. Sent replies become retrieval examples for later drafts. Sending without approval for some S3 categories is a later decision for the founder, and this plan does not schedule it.

## The launch checklist gates each stage on measured exit tests

The stages are design partners, private beta and public launch (D15, section 18). Section 17 owns every measurement and its full table of stage gates. The table below repeats its thresholds for the three exit tests that every stage shares, and adds the onboarding target of section 13.

| Exit test | To admit the first partner | To leave design partners | To leave private beta |
| --- | --- | --- | --- |
| Parser accuracy | Benchmark baselines recorded and at target | Extraction at 0.995 by the live check on every partner project. Partners edit or reject at most 20% of agent specs. | Floors held on the benchmark and on beta projects |
| Share of lines handled without a model | Above 0.999 on the benchmark replay after warm-up | Above 0.999 on every partner project for 14 days in a row | Above 0.999 across beta projects |
| Keep rate of agent-built items at 14 days | Not measured yet | At least 0.60 | At least 0.70 on at least 300 items |
| Median time to first dashboard | Not measured yet | Recorded for each partner | Under 15 minutes on self-serve projects |

### Stage 1. Design partners

Entry criteria:

- [ ] Flows 1 to 5 of section 2 pass end to end on both demo apps.
- [ ] The Mesh gates of section 17 passed: gateway throughput on the Mesh HTTP server, and loader lines per second per core.
- [ ] The first column of the exit table is met, and so is the rest of that column in section 17.
- [ ] The tenant isolation test passes on every query entry point (section 6), and the `llm` redaction guard fails closed in its test (section 14).
- [ ] One restore drill is complete (section 15).
- [ ] `signups_off` is on. Accounts exist by invitation. A feature flag lifts the free cap for partners.
- [ ] The Node and Swift quickstarts pass in CI.

Founder-only tasks:

- [ ] Confirm the product name. "Bind" is a working name (section 2). Reserve the domain, the GitHub organization and the npm scope. Nobody has checked that the `@bind` scope is free.
- [ ] Move DNS to Cloudflare. Add the records that the email provider needs for the sending domain.
- [ ] Register the GitHub App with the four read permissions (A7), and the GitHub OAuth App for sign-in (section 13). Store both secrets as section 14 says.
- [ ] Open the OVHcloud US account and order the stage-one servers. The install fee equals one month and is waived on a 12-month commitment. Delivery time is unknown (research: us-hosting.md). Wall-clock bound.
- [ ] Open the OpenRouter account and apply the privacy settings of section 14.
- [ ] Have counsel review the terms, the privacy policy, the data processing agreement and the partner agreement. Agents write the drafts. Wall-clock bound.
- [ ] Recruit and sign three to five partners against the selection tables.
- [ ] Run the Swift SDK on a physical device, the check that section 17 requires before this stage ends.

Exit tests:

- [ ] The "to leave design partners" column is met, here and in section 17. The 14-day windows make it wall-clock bound.
- [ ] Three or more partners sent production logs for 21 days. Wall-clock bound.
- [ ] Each partner had at least one real drift finding across a deploy.
- [ ] No tenant isolation failure and no loss of accepted data occurred.
- [ ] Two or more partners say they would pay the price in section 16.

### Stage 2. Private beta

Entry criteria:

- [ ] Stage 1 exit tests are met.
- [ ] Onboarding completes with no help from the founder, and the browser-driven test of section 17 covers it.
- [ ] One full billing cycle in a Stripe sandbox reconciles `usage_ledger` with the invoice. The usage page, budgets and caps work.
- [ ] The security page, the sub-processor list and the data processing agreement are published (section 14).
- [ ] The docs site has all quickstarts, the reference set, "How structuring works" and "What leaves your environment".
- [ ] The status page is live (section 15).
- [ ] The admin console has the margin page, kill switches, impersonation and the support inbox (section 13).

Founder-only tasks:

- [ ] Complete Stripe's business verification and add the bank account. Activate Stripe Tax, set the head office address and the preset product tax code, and add the first registrations (S2).
- [ ] Run the App Store check for the Swift SDK. Submit a test app that embeds the SDK through App Store Connect, which rejects apps that lack declared reasons for required-reason APIs (research: swift.md). This needs the founder's Apple Developer account. Review time is wall-clock bound.
- [ ] Publish the terms, the privacy policy and the data processing agreement.
- [ ] Invite the waitlist in batches, and stop a batch when the job queues or the margin page show strain.

Exit tests:

- [ ] The "to leave private beta" column is met, here and in section 17.
- [ ] Twenty or more projects are active, five or more of them Swift. Starting values.
- [ ] The margin page shows positive gross margin on 9 of 10 paying projects, and LLM cost per project is within twice the estimate of section 16.
- [ ] Real invoices were paid, and one failed payment ran through the `past_due` path. Stripe's two-week retry window makes this wall-clock bound.
- [ ] The beta ran two weeks with no lost record (sections 17 and 18). Wall-clock bound.

### Stage 3. Public launch

Entry criteria:

- [ ] Stage 2 exit tests are met.
- [ ] The penetration test is done, and every high finding is fixed (section 14). Scheduling a tester is wall-clock bound.
- [ ] The load test meets the design targets of section 6, and the failure tests of section 17 pass.
- [ ] The stage-three footprint is deployed (section 15).
- [ ] The SDKs and the CLI are at 1.0, and `spec_version: 1` is frozen.
- [ ] `llms.txt` and the `.md` page copies are live.
- [ ] The pricing page matches section 16, and the public copy was checked against the list of statements to avoid.
- [ ] `signups_off` is off, and the sign-in rate limits of section 13 were tested under abuse.

Founder-only tasks:

- [ ] Decide whether to list on GitHub Marketplace (section 11).
- [ ] Register for sales tax wherever Stripe's monitoring shows a threshold was passed (D12).
- [ ] Confirm reference customers and their quotes, then publish the launch posts.
- [ ] Confirm the on-call setup of section 15.

Exit tests, taken 30 days after launch:

- [ ] The private beta thresholds of the exit table still hold on self-serve projects.
- [ ] Support first-response targets were met for 9 of 10 tickets.

## Build units

| Unit | Size | Depends on |
| --- | --- | --- |
| Docs site build, `.md` copies, `llms.txt`, quickstart tests in CI | M | The public repo, `make dev` |
| Three quickstarts and the first two explanation pages | M | SDKs, section 14 |
| Generated reference pages | M | The spec schema, the query IR schema, the OpenAPI file, the CLI |
| `@bind/cli` with eight commands | L | Section 13 tokens, sections 5 and 11 |
| Error catalog, the four-field contract and its lint | S | `api`, `gateway` |
| Example apps | M | Section 17 demo apps |
| Support tickets, the support agent and the inbox | M | `llm`, the admin console, the email provider |
| MCP server | M | Section 9 tools. After private beta |

## Sources looked up for this section

| Key | URL | Used for |
| --- | --- | --- |
| S1 | https://llmstxt.org/ | The `llms.txt` format and the `.md` page convention |
| S2 | https://docs.stripe.com/tax/set-up.md | Stripe Tax setup steps |
