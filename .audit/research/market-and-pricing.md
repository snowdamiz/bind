# Market and pricing fact sheet

Researched 2026-11-26. Status key: **V** = verified, read on the source page this session. **U** = unverified, from a search summary or secondary source. Vendor pages were read through a page-summarizing fetch tool, so re-read any number on the live page before it goes into a contract or a public claim. "Derived" marks arithmetic of mine, not a vendor statement.

## 1. Sazabi

| Fact | Value | Status | Source |
|---|---|---|---|
| Headline | "AI-native observability and security" | V | https://www.sazabi.com |
| Home page taglines | "Catch the issues you didn't plan for", "Know the moment you're exposed", "Logs built for your agents", "Chart anything you already log" | V | https://www.sazabi.com |
| YC | Spring 2026 batch. Founder and CEO Sherwood Callaway. Team size 10 on the profile, 9 engineers in the launch post | V | https://ycombinator.com/companies/sazabi |
| Dashboards stance at launch | "A simple chat-based user experience instead of endless dashboards." | V | https://ycombinator.com/companies/sazabi |
| Dashboards today | "Always-live dashboards": generated from a description, charts log-based metrics, no separate metrics pipeline | V | https://www.sazabi.com |
| Detection | Finds log changes without alert rules, groups errors, traces to commit and file, sends to Slack, Teams, email, SMS with root cause | V | https://www.sazabi.com |
| Security | Scans connected repos, tracks CVEs against dependencies, flags botnets and fraud in logs | V | https://www.sazabi.com |
| Parsing stance | Accepts structured and unstructured logs as-is. No schemas, no parsing rules to write | V | https://www.sazabi.com |
| Ingest | Logs only (stdout, stderr). OpenTelemetry-compatible intake. 35+ integrations | V | https://ycombinator.com/companies/sazabi |
| GitHub use | GitHub app install is setup step one. Reads codebase for context, opens fix PRs, opens instrumentation PRs when no native integration exists, hands fix plans to Claude Code, Codex, Cursor | V | https://www.sazabi.com , https://ycombinator.com/companies/sazabi |
| Parser generation from code | Not offered. No page mentions it | V (absence) | same |
| Agent surfaces | Web, Slack, CLI, MCP, scheduled reports | V | https://ycombinator.com/companies/sazabi |
| Storage claim | "Storage is cheap enough that you never have to choose what to throw away." AI compression, materialized views, summaries | V | https://www.sazabi.com , https://siliconangle.com/2026/04/08/startup-sazabi-bets-logs-ai-agents-replace-traditional-observability-stacks/ |
| Funding | $8M seed, announced 2026-06-25. Led by J2 Ventures, Village Global, Y Combinator. Orange Collective and 60+ angels | V | https://prnewswire.com/news-releases/sazabi-raises-8-million-seed-round-to-build-the-ai-native-observability-platform-for-fast-moving-engineering-teams-302810085.html |
| Stage | Out of stealth 2026-04-08. Press release cites a closed alpha and "currently onboarding new customers". GA not stated. Self-serve pricing page is live | V | same, plus https://www.sazabi.com/pricing |
| Alpha traction (company claim) | 50 teams in two weeks, 8,000 background investigations, 2,000 issues, 200 PRs opened | V (claim) | PR Newswire link above |
| Target | Early and growth stage companies, not large enterprise | V | SiliconANGLE link above |
| Other totals | PitchBook $8.5M, Simplify $8.1M, CB Insights $500K | U | search summaries |

Sazabi pricing, per 30 days. Source https://www.sazabi.com/pricing (V).

| Plan | Price | Seats | Projects | Repos | Retention |
|---|---|---|---|---|---|
| Hobby | $50 | 2 | 1 | 5 | 7 days |
| Startup | $200 | 15 | 3 | 10 | 30 days |
| Growth | $1,000 | 45 | 10 | 25 | 90 days |
| Enterprise | Custom | Custom | Custom | Custom | Custom |

| Meter | Included in every paid plan | Overage |
|---|---|---|
| Logs ingested | 200 GB | $0.10 per GB |
| Logs scanned | 50 GB | $0.10 per GB |
| Issues | 20 | $4.00 each |
| AI credits | 500 | $0.01 each |
| Automation runs | 5,000 | $0.01 each |

No free tier. No yearly discount. Plans differ by seats, projects, repos, and retention, not by usage allowance.

## 2. AI parser and pipeline generation in existing products

No vendor below generates parsers from source code. No vendor commits the parser to the customer's repo.

| Vendor | Feature | Input | Output and where it lives | Customer-owned repo artifact | Status | Source |
|---|---|---|---|---|---|---|
| Datadog | Tap to Parse (docs also say "Auto parsing", and "Generate New Rule" in Observability Pipelines) | Sample logs. Pipelines pull samples matching the pipeline filter | Grok rule in a Grok Parser processor. Session-only calculated fields in Log Explorer | No | V. GA in Log Explorer and Log Pipelines, on request in Observability Pipelines. Blog dated 2026-09-23 | https://www.datadoghq.com/blog/tap-to-parse-logs.md |
| Dash0 | Log AI | Incoming log records. "There is nothing to configure. Log AI is always running." | Mined patterns and named attributes inside Dash0. No reviewable or editable parser. Skips structured bodies. Warm-up of a few hours | No | V | https://www.dash0.com/docs/dash0/ai/log-ai |
| New Relic | No Code Log Parsing, with "Auto detect patterns" | Sample log selected or pasted | Parsing rule under Logs > Parsing. Ingest-time attributes are permanent in NRDB. Page does not call it AI | No | V | https://docs.newrelic.com/docs/logs/ui-data/parsing.md |
| New Relic | AI-assisted Grok generation (June 2024 public preview) | Not confirmed | Grok pattern for ingest parsing | No | U. Current status not found | https://docs.newrelic.com/whats-new/2024/06/whats-new-06-11-click-to-parse.md |
| Mezmo | AI Pattern Matching in the Parse processor | 1 to 5 sample lines, sent to a third-party LLM | Regex copied into the processor's Expression field | No | V. Beta, enabled by account manager | https://docs.mezmo.com/telemetry-pipelines/parse-processor.md |
| Cribl | Copilot Editor / Pipeline Builder, Copilot Pipeline assistant | Captured or pasted sample events, optional target schema | Pipeline saved in Cribl automatically, with rollback | No | U. Docs page returned empty on fetch | https://docs.cribl.io/edge/copilot-editor-pipelines/ |
| Grafana | No AI parser generator found. Assistant writes LogQL. Adaptive Logs groups patterns for drop rates | Log streams | LogQL queries, drop recommendations | No | U | https://grafana.com/docs/grafana-cloud/machine-learning/assistant/query-assistance/logql-workflows |
| Elastic | Streams "Suggest pipeline" | Recent documents from the stream. Deterministic fingerprint grouping, then an LLM on up to 10 messages, then an agent with up to 6 iterations | Streamlang compiled to ingest pipelines. Written only after user confirms | No | V. Blog dated 2026-04-16. GA status not stated | https://www.elastic.co/observability-labs/blog/elastic-streams-ai-pipeline-generation |
| Splunk | Automated Field Extraction in Ingest Processor | Snapshot sample data. Uses LLMs | AI-generated regex inserted as SPL2 in the pipeline | No | V | https://help.splunk.com/en/data-management/process-data-at-ingest-time/use-ingest-processor/process-data-using-pipelines/extract-fields-from-event-data-using-ingest-processor |
| Observe | o11y AI "Extract from String" | First row of a column, or up to three selected cells. OpenAI integration | Extracted fields added to the dataset | No | V | https://docs.observeinc.com/docs/o11y-gpt |
| Edge Delta | AI assistant in Parse Grok Processor | One sample log | Grok pattern in the processor | No | V | https://docs.edgedelta.com/parse-grok-processor/ |
| Bronto (extra) | AI dissect pattern generation | Dataset sample, tested on a wider sample, user approves | Parser applied to future events in the dataset | No | V. Post year not shown | https://dev.to/bronto_io/log-parsing-with-ai-at-bronto-18d2 |

Source-code-derived parsers: **not found**. Searched "observability product generates log parsers from application source code repository log statements pull request" in extended mode, plus each vendor query above. No product surfaced.

## 3. PostHog Logs

| Fact | Value | Status | Source |
|---|---|---|---|
| Status | Generally available since 2026-01-29 | V | https://posthog.com/blog/logs-ga |
| Ingest | OpenTelemetry (OTLP). No proprietary SDK | V | https://posthog.com/blog/logs-ga |
| Capabilities | Search and filter by service, severity, attribute. Pattern mining ("masks the variable parts of your messages and clusters them into templates you can diff over time"). Saved views. Alerts. Sampling rules. PII scrubbing. Links to session replay, person, and error | V | https://posthog.com/docs/logs |
| AI | PostHog AI explains a record and summarizes logs. MCP lets a coding agent query logs, mine patterns, manage alerts | V | https://posthog.com/docs/logs |
| Log-derived dashboards or log-based metrics | Not mentioned on the Logs docs page or the GA post | V (absence) | same |
| Free tier | 10 GB per month | V | https://posthog.com/docs/logs/pricing.md , https://posthog.com/pricing.md |
| Price | $0.25 per GB from 10 to 300 GB. $0.15 per GB above 300 GB | V | same |
| Retention | 14 days default. Custom retention $0.05 per GB per month kept, not capped by billing limits | V | https://posthog.com/docs/logs/pricing.md |
| Seats and query fees | "no per-seat or query fees" | V | https://posthog.com/blog/logs-ga |
| Conflict | One search summary reported a 50 GB free tier. Both fetched pages say 10 GB | U | search summary |

PostHog's agent layer, which matters more than the viewer.

| Fact | Status | Source |
|---|---|---|
| Self-driving lists logs as a signal source. "When a report is actionable, PostHog opens a pull request for you to review and merge." Billed in AI credits, first month 1,000 credits ($10) for up to 5 reports | V | https://posthog.com/docs/self-driving |
| Scouts are scheduled agents that run unprompted, hourly for most, and emit signals. Invite-only as of 2026-06-23. Tools limited to emitting signals and a scratchpad. "keep a dashboard tidy automatically" is listed as future direction | V | https://posthog.com/blog/what-is-a-scout.md |
| "Last week, the majority of dashboards were created by agents" via PostHog AI, MCP, API, or onboarding wizard (2026-05-01) | V | https://posthog.com/blog/posthogs-next-chapter.md |
| A "Dashboard maintainer" scout exists. 56.4% of dashboards built with AI | U | search summary of https://posthog.com/docs/self-driving and https://posthog.com/newsletter/analytics-changed.md |

## 4. Log pricing, November 2026

| Vendor | Price per GB ingested | Included retention | Free tier | Seat or platform fee | Status | Source |
|---|---|---|---|---|---|---|
| Datadog ingest | $0.10 per GB | None. Ingest only | None listed | None for logs | V | https://www.datadoghq.com/pricing/list/ |
| Datadog index | Per 1M events, annual / monthly / on-demand. 3-day $1.06 / $1.27 / $1.59. 7-day $1.27 / $1.52 / $1.91. 15-day $1.70 / $2.04 / $2.55. 30-day $2.50 / $3.00 / $3.75 | By tier | None | None | V | same |
| Datadog Flex | $0.05 per 1M events stored (annual). Flex Starter $0.60 per 1M | Up to 15 months | None | None | V | same |
| Grafana Cloud | Three "starts at" rates. Process $0.05, write $0.40, retain $0.10 per GB. Derived $0.45 per GB before extra retention | 30 days on Pro, 14 days on Free | 50 GB per month | Pro $19 per month. Enterprise $25,000 per year minimum | V | https://grafana.com/pricing/ , https://grafana.com/docs/grafana-cloud/platform/pricing-and-usage/logs/ |
| Axiom | $0.12 per GB above 1 TB, falling to $0.06. Query compute $0.20 per GB-hour above 100. Storage $0.03 per GB-month compressed above 100 GB | Configurable. 30 days on Personal | Personal: 500 GB per month, 25 GB storage | $25 per month platform fee | V | https://axiom.co/pricing |
| Better Stack | Ingest $0.10 EU, $0.15 US, $0.35 Singapore. Retention $0.05 / $0.08 / $0.18 per GB-month. Bundles from $30 (EU) for 40 GB | 30 days in bundles | 3 GB, 3 days | Team members free. Responder $34 per month | V | https://betterstack.com/pricing |
| SigNoz Cloud | $0.30 per GB | 15 days | None stated | $49 per month including $49 usage. No seat pricing | V | https://signoz.io/pricing/ |
| ClickHouse managed observability (ClickStack) | $0.10 per uncompressed GB in beta. List $0.20 after GA. Enterprise $0.13 beta, $0.26 list | 30 days | Trial only | None listed | V | https://clickhouse.com/pricing/observability.md |
| New Relic | $0.40 per GB. Data Plus $0.60 per GB | At least 8 days on free. Paid default not stated | 100 GB per month | Core user $49. Full platform user $99 Standard, $349 Pro annual | V | https://newrelic.com/pricing |
| Honeycomb | Event priced. Pro "$150 / 50M events". Telemetry pipeline "Starting at $0.10 / GB" | Not found on page | 20M events per month | Unlimited seats | V | https://www.honeycomb.io/pricing |
| PostHog | $0.25 per GB, then $0.15 above 300 GB | 14 days | 10 GB | None | V | https://posthog.com/pricing.md |
| Sentry Logs | $0.50 per GB | Not logs-specific. 30-day lookback on Developer, up to 90 on Team and Business | 5 GB on every plan | Team $29 per month, Business $89. Unlimited users | V | https://sentry.io/pricing/ |
| Cloudflare Workers Logs, until 2026-11-30 | $0.60 per million events above 20M per month | 7 days | 200,000 events per day, 3 days | Workers Paid plan | V | https://developers.cloudflare.com/workers/observability/logs/workers-logs/ |
| Cloudflare Observability, from 2026-12-01 | $0.25 per GB. Storage $0.10 per GB-month | 7 days | 0.5 GB per day free. 50 GB per cycle on paid | Workers Paid plan | V | https://developers.cloudflare.com/observability/pricing/ |
| Dash0 (extra) | Per record. $0.06 per 1M ingested plus $0.54 per 1M stored | 30 days | 14-day trial | None listed | V | https://www.dash0.com/pricing |
| Coralogix (extra) | Headline $0.42 per GB. Frequent Search $1.15, Monitoring $0.50 | Customer S3 bucket | Not found | Unlimited users | V | https://coralogix.com/pricing/ |
| Sazabi | $0.10 per GB overage on ingest and on scan | 7, 30, or 90 days by plan | None | $50 to $1,000 per 30 days, seat-capped | V | https://www.sazabi.com/pricing |

Derived comparison. Datadog at 15-day index on annual terms costs $0.10 plus $1.70 per GB if one event is 1 KB, about $1.80 per GB. That event size is an assumption, not a Datadog figure.

## 5. Product analytics pricing reference

| Vendor | Metric | Free tier | List price | Seats | Status | Source |
|---|---|---|---|---|---|---|
| PostHog | Per event | 1M events per month | $0.00005 per event from 1M to 2M, falling to $0.000009 above 250M. Optional platform packages $250, $750, $2,000 per month | "There are no per-seat charges." | V | https://posthog.com/pricing.md |
| Mixpanel | Per event. Page says events, not MTU | 1M events per month | Growth, yearly billing: 1.5M $100, 2M $185, 5M $438, 10M $840, 20M $1,635 per month. Monthly billing: 10M $1,176 | Unlimited on all plans | V | https://mixpanel.com/pricing/ |
| Amplitude | Per event, with an MTU cap shown on Plus ("Up to 700K MTU / 70M EV") | 2M events per month | Plus starts at $0, scales to 70M events, rates behind an estimator. Growth and Enterprise by quote | Unlimited on all plans | V | https://amplitude.com/pricing |
| PostHog AI | Per credit | 500 credits | $0.01 per credit | None | V | https://posthog.com/pricing.md |

All three bill on event volume with unlimited seats. Per-seat pricing is absent from this category.

## 6. AI-native observability and analytics entrants

Two questions per row. **Code→parsers**: does it derive parsers or schemas from source code. **Unprompted dashboards**: does an agent build persistent dashboards without being asked. "No" means no source page describes it.

| Product | What it does | Code→parsers | Unprompted dashboards | Notes | Status | Source |
|---|---|---|---|---|---|---|
| Sazabi | Logs-only agent that detects, investigates, opens fix PRs | No | No. Dashboards come from a user description | See section 1 | V | https://www.sazabi.com |
| PostHog AI, Scouts, Self-driving | Chat over product data, scheduled scouts that emit signals, agents that open PRs | No | No today. Dashboard upkeep listed as future direction | Logs are a signal source | V | https://posthog.com/docs/self-driving , https://posthog.com/blog/what-is-a-scout.md |
| Datadog Bits AI | Agents for investigation, chat, code fixes, database tuning | No | No | AI Credits "Starting At $ 500" per 500 credits per month, $1.30 on demand. Investigation about 2.5 credits, Code Fix about 5 | V | https://www.datadoghq.com/pricing/?product=bits-ai-sre |
| Grafana Assistant | Chat agent for queries, dashboards, investigations, plus Watchers | No | No. Dashboards are built on request | Token metered. Investigations metered from 2026-10-01. Watchers billed from 2026-12-01 | V | https://grafana.com/docs/grafana-cloud/platform/grafana-assistant/pricing.md |
| Grafana Assistant price | Pro $20 per active AI user with 40M tokens, $2 per extra 1M tokens | n/a | n/a | | U | search summary of https://www.grafana.com/pricing/ |
| Honeycomb Canvas | AI-guided investigation workspace with background alert triage | No | No | GA 2025-11-19, available to all users | V | https://www.honeycomb.io/blog/canvas-is-now-ga-ai-guided-observability-for-modern-teams |
| Axiom | AI features not confirmed | Not found | Not found | Docs URL tried returned 404 | not found | https://axiom.co/pricing |
| Coralogix Olly | Autonomous multi-agent observability assistant, GA 2025-12-05 | No | Not found | Pricing page lists AI at "$1.50 per 1M tokens" for AI evaluation workloads | U for Olly, V for token price | https://coralogix.com/pricing/ |
| Dash0 Log AI, Agent0 | Pattern mining and severity inference at ingest. Agent0 is a credit-metered agent | No | No | AI credits $0.60 each. AutoMerge 1 credit per PR | V | https://www.dash0.com/pricing , https://www.dash0.com/docs/dash0/ai/log-ai |
| Resolve AI | "A complete SRE platform delivering the highest quality per token." | No | No | $125M Series A at $1B (2026-02), $40M at $1.5B (2026-04) | V for product, U for funding | https://resolve.ai , https://techcrunch.com/2026/02/04/ai-sre-resolve-ai-confirms-125m-raise-unicorn-valuation/ |
| Traversal | "The AI SRE for the enterprise". Grounds answers in telemetry and code, reviews PRs for incident risk | No | No | $120M Series B at $1B on 2026-11-03 | V for product, U for funding | https://traversal.com , https://dealroom.co/news/169321-traversal-raises-120m-at-1b-valuation-to-automate-incident-response/ |
| Cleric | Autonomous AI SRE | Not found | Not found | $4.3M seed 2024-03, $5.5M 2025-12. Primary page returned 403 | U | https://www.businesswire.com/news/home/20251209625361/en |
| Hud | Runtime code sensor that "learns how every function in your app runs in production" and scores PR risk | No | No. Ships an "Impact Map" | $21M total funding claimed | V for product, U for funding | https://www.hud.io , https://www.prnewswire.com/news-releases/hud-ships-first-runtime-code-sensor-to-bring-production-reality-to-code-generation-302637854.html |
| Deductive AI | AI SRE agents for root cause | Not found | Not found | $7.5M seed 2025-11. Reported acquired by Elastic in 2026 | U | https://pulse2.com/deductive-ai-secures-7-5-million-seed-to-transform-software-reliability-with-intelligent-sre-agents |

## 7. LLM cost framing

| Statement | Vendor | Status | Source |
|---|---|---|---|
| "At launch, the average investigation cost $25 and took 11 minutes." Now "about $4 per investigation", an "84% lower average cost". Credited to newer models, model routing, processing data before it reaches the model, and an in-house model named Scout that matches leading models "at a lower inference cost" | Datadog, 2026-11-02 | V | https://www.datadoghq.com/blog/bits-investigations-cost-speed-accuracy.md |
| "The first stage of our process doesn't involve a reasoning model. It's actually deterministic." The LLM sees up to 10 messages per format group | Elastic, 2026-04-16 | V | https://www.elastic.co/observability-labs/blog/elastic-streams-ai-pipeline-generation |
| Deterministic log-format fingerprint acts as "an effective compression layer" before the LLM. Goal is "to maximize variance coverage while minimizing token usage". Cutting to 10 logs per category cost 2% parsing accuracy. 94% parsing accuracy on Loghub. Fingerprint alone clustered 10 of 16 sources with no LLM | Elastic, 2026-02-10 | V | https://www.elastic.co/observability-labs/blog/automated-log-parsing-ml-streams |
| Core principle is "ensuring that AI features don't lead to skyrocketing costs for customers". Log AI "processes billions of logs daily without additional overhead" | Dash0, 2024-12-10 | V | https://www.dash0.com/blog/ai-in-dash0-building-the-future-of-observability |
| AI generates a pattern from a sample offline. The saved pattern runs on future events. Not every pattern is applied online because of runtime cost | Bronto | V | https://dev.to/bronto_io/log-parsing-with-ai-at-bronto-18d2 |
| "You pay for the work agents do, in AI credits." | PostHog | V | https://posthog.com/docs/self-driving |
| Language models condense log data. AI decides what to retain, summarize, or tier down | Sazabi, 2026-04-08 | V | https://siliconangle.com/2026/04/08/startup-sazabi-bets-logs-ai-agents-replace-traditional-observability-stacks/ |
| A vendor stating a dollar cost of running an LLM across raw log volume | none | not found | Searched "cost of running LLM over every log line observability vendor blog LLM logs too expensive templates pattern mining hot path" in extended mode |

Pattern across vendors: models run on samples or on investigations, never per log line. AI work is sold as a separate credit or token meter (Datadog $1.00 to $1.30 per credit, Dash0 $0.60, PostHog and Sazabi $0.01).

## 8. Assumption check

| Assumption | Verdict | Evidence |
|---|---|---|
| Sazabi is YC with an $8M seed | True | Section 1 |
| Sazabi is focused on alerts and root cause | Partly true. Also sells security monitoring and dashboards | Section 1 |
| Sazabi is positioned as "less dashboards, more answers" | Partly true. That phrase was not found. Launch copy says "instead of endless dashboards". The home page now sells "Always-live dashboards" | Section 1 |
| Sazabi searches raw text | Not confirmed. It ingests logs as-is with no parsing rules, and also offers "structured field and pattern queries" | Section 1 |
| Sazabi uses GitHub for bug fixes, not parser generation | True, with more uses. Code context, fix PRs, instrumentation PRs, code scanning | Section 1 |
| Datadog has "Tap to Parse", generating parsers from log samples | True | Section 2 |
| Dash0 generates parsers from log samples | Partly true. Input is logs, not code. Output is automatic pattern mining with no parser artifact | Section 2 |
| New Relic generates parsers from log samples | True for samples. The current docs page does not call it AI | Section 2 |
| Mezmo generates parsers from log samples | True. Beta, regex only, 1 to 5 lines | Section 2 |
| Cribl generates parsers from log samples | Likely true, unverified this session | Section 2 |
| PostHog Logs is a plain log viewer with no agent-built dashboards | Partly false. It has pattern mining, alerts, sampling, AI explain, and MCP. Logs feed Self-driving agents that open PRs. No log-derived dashboards were found | Section 3 |
| Commodity log ingest sells for $0.10 to $0.25 per GB | Partly true. Datadog ingest, Sazabi, Better Stack, ClickHouse, Axiom, PostHog, and Cloudflare sit in that band. SigNoz $0.30, New Relic $0.40, Grafana about $0.45, and Sentry $0.50 sit above it. Datadog's $0.10 excludes indexing | Section 4 |

## 9. Gaps

- Axiom AI features. Docs URL returned 404. Not re-searched.
- Honeycomb retention. Not on the pricing page content.
- Cribl, Cleric. Primary pages returned empty or 403.
- Grafana Assistant per-user price, Coralogix Olly pricing, and all funding figures outside Sazabi come from search summaries.
- Sazabi product docs were not read. Home page, pricing page, YC profile, and press only.
