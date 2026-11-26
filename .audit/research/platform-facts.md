# Platform facts: GitHub App, OTLP logs, LLM providers

Researched 2026-11-26. Status key: **V** = verified (read on the source page this session, extracted through a fetch tool that summarises the page, so re-check exact wording before quoting it publicly). **U** = unverified (memory, search snippet, or inference). **NF** = not found.

## 1. GitHub App permissions and events

Source for the permission rows: https://docs.github.com/en/rest/authentication/permissions-required-for-github-apps
Source for the event rows: https://docs.github.com/en/webhooks/webhook-events-and-payloads

| Need | Repository permission | Level | Status |
|---|---|---|---|
| Read files, tarball, trees, commits; git clone over HTTPS | Contents | read | V |
| Create refs (branches), commits, files | Contents | write | V |
| Create or change files under `.github/workflows` | Workflows | write (extra, only for those paths) | V |
| Open and read pull requests | Pull requests | write (read to list) | V |
| Create and update check runs with annotations | Checks | write | V |
| Read deployments and deployment statuses | Deployments | read | V |
| Legacy commit statuses (`POST /statuses/{sha}`), not needed for check runs | Commit statuses | write | V |
| Metadata | Metadata | read. Mandatory and granted automatically | U (fetched pages did not state it) |

| Webhook event | Permission needed to subscribe | Notes | Status |
|---|---|---|---|
| `push` | Contents read | No event if >5000 branches pushed at once. No tag events if >3 tags at once. `commits` array capped at 2048 | V |
| `pull_request` | Pull requests read | | V |
| `check_run`, `check_suite` | Checks read | `rerequested` and `requested_action` arrive on `check_run` | V |
| `deployment`, `deployment_status` | Deployments read | | V |
| `create`, `delete` | Contents read | Not fired when >3 tags at once | V |
| `repository` | Metadata read | `deleted` action is not sent to GitHub Apps | V |
| `installation`, `installation_repositories` | none | Sent to every app by default, cannot be subscribed manually | V |

Minimum set: **Contents write, Pull requests write, Checks write, Deployments read, Metadata read.** Add Workflows write only if a parser PR may touch workflow files. Permission changes after install need each account owner's approval, and the installation keeps the old permissions until then (V, https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/choosing-permissions-for-a-github-app).

## 2. Checks API and pushing to PR branches

Source unless noted: https://docs.github.com/en/rest/checks/runs

| Fact | Value | Status |
|---|---|---|
| Who can write checks | GitHub Apps only. OAuth apps and users can only read | V |
| Annotations per request | 50. Send more through repeated Update calls, which append | V |
| Total annotations per check run | No total stated on the page | NF (searched the Checks runs reference) |
| `output.summary`, `output.text` | 65535 characters each | V |
| Annotation `message`, `raw_details` | 64 KB each. `title` 255 characters | V |
| Annotation levels | `notice`, `warning`, `failure`. Columns only when start and end line match | V |
| Action buttons | Max 3. Label 20, description 40, identifier 20 characters. Click sends `check_run.requested_action` | V |
| Suggested fix inside a check run or annotation | Not supported. Only the action button exists | V (absence on the page) |
| Suggested change alternative | PR review comment with a suggestion block. People with write access apply one or a batch as a commit | Apply flow V (https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/reviewing-changes-in-pull-requests/incorporating-feedback-in-your-pull-request). Suggestion block syntax U |
| Re-run | `POST .../check-runs/{id}/rerequest` fires `check_run` with action `rerequested`. Resets the suite to queued, does not update the run. 403 if the run belongs to another app | V |
| Conclusions | Include `action_required`, `neutral`, `skipped`. `stale` is set only by GitHub | V |
| Retention | Max 1000 check runs with the same name, older ones deleted automatically | V |
| Forks | Pushes to a branch in a fork are not detected and return an empty `pull_requests` array | V |
| Required check | A rule can pin the expected source app. Any other source cannot satisfy it. Passing conclusions are success, skipped, neutral | V (https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches) |
| Ruleset source-app wording | "App must be installed with `statuses:write` and must have recently submitted a check run" | V as read, but confirm whether a Checks-only app qualifies (https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets) |
| Required check that never reports | Behaviour not stated on the pages read | NF |

| Adding commits to a customer PR | Fact | Status |
|---|---|---|
| Same-repo branch | Contents write lets the app push by git or by the Git Data API (blobs, trees, commits, refs) | V (permission table) |
| Fork PR | "Allow edits from maintainers" lets anyone with push access to the upstream repo commit to the branch. Documented for user-owned forks | V (https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/working-with-forks/allowing-changes-to-a-pull-request-branch-created-from-a-fork) |
| Fork PR with an installation token | Whether an installation token of an app installed only on the upstream repo can push to the fork branch | NF in GitHub Docs. Community reports say it fails with "Resource not accessible by integration". Treat as unsupported and fall back to a suggestion comment (U) |

## 3. Getting the code

| Method | Limits | Status | Source |
|---|---|---|---|
| Installation token | Expires 1 hour after creation. New format `ghs_APPID_JWT` rolling out since 2026-04-27, so do not assume 40 characters | V | https://docs.github.com/en/rest/apps/apps |
| Token scoping | `repositories` or `repository_ids` (up to 500) plus `permissions` to narrow below the app's grant | V | same |
| Git over HTTPS | `https://x-access-token:TOKEN@github.com/owner/repo.git`. Needs Contents | V | https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-as-a-github-app-installation |
| Shallow clone `--depth=1` | GitHub recommends it only for builds that delete the repo afterwards. Later fetches from a shallow clone are expensive | V (post dated 2020, updated 2021) | https://github.blog/open-source/git/get-up-to-speed-with-partial-clone-and-shallow-clone/ |
| Partial clone | Blobless `--filter=blob:none` for clones kept across builds. Treeless `--filter=tree:0` for single-build throwaways | V | same |
| Sparse checkout with partial clone | Works on github.com | U | |
| Tarball `GET /tarball/{ref}` | 302 redirect. Private-repo link expires after 5 minutes. Contents read | V | https://docs.github.com/en/rest/repos/contents |
| Contents API | Up to 1 MB full features. 1 to 100 MB raw or object media type only. Over 100 MB unsupported. Directory listing capped at 1000 files | V | same |
| Git Trees recursive | 100,000 entries and 7 MB, then `truncated: true`. Fall back to one subtree per request | V | https://docs.github.com/en/rest/git/trees |
| Repo size guidance | Under 1 GB recommended, under 5 GB strongly recommended. Files over 100 MiB blocked | V | https://docs.github.com/en/repositories/working-with-files/managing-large-files/about-large-files-on-github |

## 4. Rate limits

Source: https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api (all V)

| Limit | Value |
|---|---|
| Installation token, primary | 5000 requests per hour per installation |
| Scaling | +50 per hour per repository above 20 repositories, +50 per hour per user above 20 users (organization installs). Cap 12,500 per hour |
| Installation on a GitHub Enterprise Cloud organization | 15,000 per hour |
| Secondary: concurrency | 100 concurrent requests, shared by REST and GraphQL |
| Secondary: points | 900 per minute for REST, 2000 per minute for GraphQL. GET 1 point, write 5 points |
| Secondary: CPU | 90 seconds of CPU per 60 seconds of real time |
| Secondary: content creation | 80 content-creating requests per minute, 500 per hour |
| On limit | 403 or 429. Honour `retry-after`, else wait for `x-ratelimit-reset`, else wait one minute, then exponential backoff. Continued abuse can get the integration banned |

Git clone traffic limits: NF on this page.

## 5. Webhooks

| Fact | Value | Status | Source |
|---|---|---|---|
| Response deadline | 2XX within 10 seconds, else the delivery is marked failed | V | https://docs.github.com/en/webhooks/using-webhooks/best-practices-for-using-webhooks |
| Automatic retry | None. "GitHub does not automatically redeliver failed deliveries" | V | https://docs.github.com/en/webhooks/using-webhooks/handling-failed-webhook-deliveries |
| Redelivery | Manual or by API. App webhook: `GET /app/hook/deliveries` and `POST /app/hook/deliveries/{delivery_id}/attempts`, authenticated with the app JWT | V | https://docs.github.com/en/rest/apps/webhooks |
| Redelivery window | Past 3 days on github.com (GHES docs say 7) | U (search snippet) | https://docs.github.com/en/webhooks/testing-and-troubleshooting-webhooks/redelivering-webhooks |
| Idempotency key | `X-GitHub-Delivery` GUID. A redelivery keeps the same value | V | best-practices page |
| Signature | `X-Hub-Signature-256` = `sha256=` + HMAC-SHA256 hex of the raw body with the webhook secret. Compare in constant time. `X-Hub-Signature` (SHA-1) is legacy | V | https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries |
| Payload cap | 25 MB | V | https://docs.github.com/en/webhooks/webhook-events-and-payloads |
| Ordering guarantee | Not stated | NF | |
| Recommended pattern | Verify signature, enqueue, return 2XX, process async, dedupe on delivery GUID, check `X-GitHub-Event` and `action`, run a scheduled job that lists failed deliveries and redelivers them | V | best-practices and failed-deliveries pages |

## 6. Monorepos and CODEOWNERS

| Fact | Status | Source |
|---|---|---|
| Common pattern is a config file in the repo that lists directories. Dependabot uses `directory` or `directories` (globs and `*`), relative to the repo root | V | https://docs.github.com/en/code-security/dependabot/working-with-dependabot/dependabot-options-reference |
| No GitHub-level path scoping exists for an app installation. Scoping is per repository only | U | |
| CODEOWNERS lives in `.github/`, root, or `docs/`. First found wins. Under 3 MB. Last matching pattern wins. No `!` negation or `[ ]` ranges | V | https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-code-owners |
| Owners are auto-requested when a non-draft PR touches their paths. No exception for app-authored PRs is documented | V (app case not addressed) | same |
| With "Require review from Code Owners", one owner's approval per owned path is needed. A parser PR that writes into an owned path needs that owner | V | same |
| A PR author cannot approve their own PR, so the app cannot self-approve | V | https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/reviewing-changes-in-pull-requests/approving-a-pull-request-with-required-reviews |

## 7. GitHub Marketplace

| Fact | Status | Source |
|---|---|---|
| All listings: public app, privacy policy link, contact info, webhook handling for plan changes, accepted Developer Agreement. Organization-owned apps are listed by an owner | V | https://docs.github.com/en/apps/github-marketplace/creating-apps-for-github-marketplace/requirements-for-listing-an-app |
| Paid plans: at least 100 installations, owning organization is a verified publisher, must handle purchase, upgrade, downgrade, cancellation and trial events | V | same |
| A free plan is not allowed if a paid service is sold outside Marketplace. Once eligible, at least one paid plan must be offered in Marketplace | V | https://docs.github.com/en/apps/github-marketplace/selling-your-app-on-github-marketplace/pricing-plans-for-github-marketplace-apps |
| Plan types: free, flat rate, per unit. Monthly and yearly. Free trial fixed at 14 days | V | same |
| Revenue share: GitHub keeps 5% (25% before 2021-01-01). Payout at the end of the following month once monthly revenue reaches 500 USD | V | https://docs.github.com/en/apps/github-marketplace/selling-your-app-on-github-marketplace/receiving-payment-for-app-purchases |
| Marketplace listing itself is optional. An app can be installed from its public page without one | U | |

## 8. Auto-merge, branch protection, rulesets

| Fact | Status | Source |
|---|---|---|
| Auto-merge must be enabled in repository settings. People with write permission enable it per PR. It is offered only when a requirement is still unmet | V | https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/incorporating-changes-from-a-pull-request/automatically-merging-a-pull-request |
| Auto-merge is switched off when someone without write permission pushes to the head branch or the base branch changes | V | same |
| API: GraphQL mutation `enablePullRequestAutoMerge` (`pullRequestId`, `mergeMethod`, `expectedHeadOid`, ...) | V | https://docs.github.com/en/graphql/reference/pulls |
| Whether an installation token may call that mutation, and with which permissions | NF on the pages read. Expected to need Pull requests write and Contents write (U) | |
| Required reviews still apply to app PRs. The app cannot approve its own PR | V | approving-a-pull-request page above |
| Ruleset bypass list can include roles, teams, and GitHub Apps. Multiple rulesets combine and the most restrictive rule wins | V | https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/about-rulesets |
| Classic branch protection "restrict who can push" can list installed GitHub Apps with write access. Bypass lists exist only in organization-owned repos | V | about-protected-branches page above |
| Customer setup for hands-off merge: enable auto-merge, and either require no human review on parser paths or add the app to the ruleset bypass list | Inference from the rows above | |

## 9. OTLP for logs

Source: https://opentelemetry.io/docs/specs/otlp/ (OTLP 1.11.1, logs signal Stable). All V unless marked.

| Item | Value |
|---|---|
| HTTP | `POST /v1/logs`, default port 4318, body `ExportLogsServiceRequest` |
| gRPC | Port 4317, unary call with `ExportLogsServiceRequest` / `ExportLogsServiceResponse`. Service name `opentelemetry.proto.collector.logs.v1.LogsService`, method `Export` (U, not printed on the spec page) |
| Content types | `application/x-protobuf`, `application/json`. JSON: hex trace and span IDs, integer enums, lowerCamelCase keys, 64-bit ints as decimal strings, ignore unknown fields |
| Compression | Servers must accept `none` and `gzip`. HTTP uses `Content-Encoding: gzip` |
| Success | HTTP 200 with `ExportLogsServiceResponse`, `partial_success` unset |
| Partial success | HTTP 200 with `partial_success.rejected_log_records` and `error_message`. Client MUST NOT retry |
| HTTP retryable | 429, 502, 503, 504. All other 4xx and 5xx are not retried. 400 for bad data, with a `Status` body |
| Throttling | Return 429 or 503, optionally with `Retry-After`. Clients should honour it, else exponential backoff. gRPC: `UNAVAILABLE` with `RetryInfo` |
| gRPC retryable | CANCELLED, DEADLINE_EXCEEDED, ABORTED, OUT_OF_RANGE, UNAVAILABLE, DATA_LOSS. RESOURCE_EXHAUSTED only with `RetryInfo` |
| Size | Recommended default request limit 64 MiB. HTTP 413 when exceeded |

## 10. LogRecord data model

Source: https://opentelemetry.io/docs/specs/otel/logs/data-model/ (Stable, V)

| Field | Type |
|---|---|
| Timestamp, ObservedTimestamp | uint64 nanoseconds since epoch |
| TraceId, SpanId, TraceFlags | bytes, bytes, byte |
| SeverityText, SeverityNumber | string, int (1-4 TRACE, 5-8 DEBUG, 9-12 INFO, 13-16 WARN, 17-20 ERROR, 21-24 FATAL) |
| Body | AnyValue. May be a string or structured data (arrays and maps) |
| Attributes | key to AnyValue collection |
| Resource, InstrumentationScope | as in other signals |
| EventName | string. "A log record with a non-empty event name is an Event" |

## 11. Source location attributes and who fills them

Source for names: https://opentelemetry.io/docs/specs/semconv/registry/attributes/code/ (V)

| Attribute | Type | Stability | Replaces |
|---|---|---|---|
| `code.file.path` | string | Stable | `code.filepath` |
| `code.line.number` | int | Stable | `code.lineno` |
| `code.column.number` | int | Stable | `code.column` |
| `code.function.name` | string | Stable | `code.function` and `code.namespace` |
| `code.stacktrace` | string | Stable | |

| Bridge | Fills `code.*` | Default | Status | Source |
|---|---|---|---|---|
| Python `opentelemetry-sdk` `LoggingHandler` | file path, function name, line number, always | On, but the class emits a DeprecationWarning pointing to the contrib handler | V | https://raw.githubusercontent.com/open-telemetry/opentelemetry-python/main/opentelemetry-sdk/src/opentelemetry/sdk/_logs/_internal/__init__.py |
| Python `opentelemetry-instrumentation-logging` handler | same three | Off. Needs `log_code_attributes` | V | https://raw.githubusercontent.com/open-telemetry/opentelemetry-python-contrib/main/instrumentation/opentelemetry-instrumentation-logging/src/opentelemetry/instrumentation/logging/handler.py |
| Go `otelslog` | file path, function name, line number (semconv v1.45.0) | Off. Needs `WithSource(true)` | V | https://raw.githubusercontent.com/open-telemetry/opentelemetry-go-contrib/main/bridges/otelslog/handler.go |
| Java Logback appender | "source code attributes" (exact keys not listed in the README) | Off. `captureCodeAttributes`, or agent property `otel.instrumentation.logback-appender.experimental.capture-code-attributes`. Docs warn of overhead | V | https://raw.githubusercontent.com/open-telemetry/opentelemetry-java-instrumentation/main/instrumentation/logback/logback-appender-1.0/library/README.md |
| Java Log4j2 appender | same | Off. `captureCodeAttributes`. Overhead warning | V | https://raw.githubusercontent.com/open-telemetry/opentelemetry-java-instrumentation/main/instrumentation/log4j/log4j-appender-2.17/library/README.md |
| JS pino, winston, bunyan instrumentation | None. READMEs say "does not currently generate any attributes from semantic conventions" (pino, winston). Bunyan README has no `code.*` mention | Not available | V | https://raw.githubusercontent.com/open-telemetry/opentelemetry-js-contrib/main/packages/instrumentation-pino/README.md (and `instrumentation-winston`, `instrumentation-bunyan`) |

Consequence: JavaScript needs the thin SDK or a build-time step to supply the call site. No bridge fills `code.*` with zero configuration except the deprecated Python SDK handler.

## 12. Version attributes

| Attribute | Stability | Status | Source |
|---|---|---|---|
| `service.name`, `service.version` | Stable | V | https://opentelemetry.io/docs/specs/semconv/registry/attributes/service/ |
| `deployment.environment.name` | Stable. Replaces deprecated `deployment.environment` | V | https://opentelemetry.io/docs/specs/semconv/registry/attributes/deployment/ |
| `deployment.id`, `deployment.name`, `deployment.status` | Development | V | same |
| `vcs.ref.head.revision` (commit SHA) | Release Candidate | V | https://opentelemetry.io/docs/specs/semconv/registry/attributes/vcs/ |
| `vcs.ref.head.name`, `vcs.ref.head.type`, `vcs.repository.url.full`, `vcs.repository.name`, `vcs.provider.name`, `vcs.change.id` | Release Candidate | V | same |
| Any SDK or resource detector that sets `vcs.*` automatically | NF. Plan for the customer to set it through `OTEL_RESOURCE_ATTRIBUTES` | U | |

## 13. Events API

| Fact | Status | Source |
|---|---|---|
| There is no separate Events API in the current spec. The Logs API (Stable) is for appenders and for direct calls, and Emit takes an optional Event Name | V | https://opentelemetry.io/docs/specs/otel/logs/api/ |
| An event is a LogRecord with a non-empty EventName | V | https://opentelemetry.io/docs/specs/otel/logs/data-model/ |
| Event semantic conventions are in Development. Event names must not contain dynamic values. Prefer attributes, body only for a display string | V | https://opentelemetry.io/docs/specs/semconv/general/events/ |
| Java appenders map the key `otel.event.name` to EventName | V | Logback and Log4j READMEs above |

## 14. Retention, ZDR, training

| Provider | Default retention | Zero retention | How to get it | Excluded from ZDR | Training | Status and source |
|---|---|---|---|---|---|---|
| Anthropic API | Inputs and outputs deleted within 30 days. Flagged content up to 2 years, safety scores up to 7 years | "Legacy ZDR" per organization | Contact sales. Not self-serve | Batch (29-day retention), Files API, code execution, MCP connector, Agent Skills, Managed Agents, Console. Prompt caching IS eligible. Structured outputs cache the schema up to 24 h | Not used by default | V. https://platform.claude.com/docs/en/manage-claude/api-and-data-retention, https://privacy.claude.com/en/articles/7996866-how-long-do-you-store-my-organization-s-data, https://privacy.claude.com/en/articles/7996868-is-my-data-used-for-model-training |
| Anthropic, Covered Models | Fable 5/5.1/5.2 and Mythos 5/5.1/5.2 require 30-day retention on every platform | Only under Enterprise Frontier Safeguards (beta) or express authorization | Enterprise program | Legacy ZDR orgs get a 400 on these models | same | V. first URL above |
| OpenAI API | Abuse monitoring logs up to 30 days | ZDR or Modified Abuse Monitoring, per org or per project | Prior approval, contact sales | Batches, Files, Vector Stores, Assistants, Threads, Conversations, Agents, Fine-tuning, Evals. Prompt caching stays usable (cache deleted after 24 h). Default background mode stores about 10 minutes | Not used unless opted in | V. https://developers.openai.com/api/docs/guides/your-data |
| AWS Bedrock | Mode `inherit` falls back to the model default. Most models allow `none` and persist nothing. Providers have no access to prompts | `data_retention_mode: none`, per Region, account or project | Self-serve API call, enforceable by SCP | Models that require retention are blocked under `none`: Claude Fable 5/5.1/5.2 need `aws_review` (all traffic kept up to 30 days inside AWS, flagged traffic may be human-reviewed by AWS). OpenAI models keep classifier-flagged traffic up to 30 days. ZDR on those needs the AWS account team | Content not shared with model providers | V. https://docs.aws.amazon.com/bedrock/latest/userguide/data-retention.html, https://docs.aws.amazon.com/bedrock/latest/userguide/abuse-detection.html, https://docs.aws.amazon.com/bedrock/latest/userguide/data-protection.html |
| Google Vertex AI (Gemini) | In-memory cache up to 24 h by default, plus durable cache on some models. Flagged prompts may be logged up to 90 days unless the customer has a Master Agreement | Yes, by configuration | Self-serve: set `disableCache: true`, keep request logging off, `store=false` on Interactions API. Abuse-logging exemption needs a Master Agreement or the account team | Grounding with Google Search (3 days) and Maps (30 days), Deep Research (7 days), session resumption | Not used without permission | V. https://docs.cloud.google.com/vertex-ai/generative-ai/docs/data-governance, https://docs.cloud.google.com/vertex-ai/generative-ai/docs/learn/abuse-monitoring |
| Vertex partner "advanced" models | All prompts and responses logged up to 30 days. Fable 5 and Mythos 5 require sharing with Anthropic for abuse monitoring | Needs provider approval | Account team | | | V. abuse-monitoring URL above |

## 15. EU-only inference

| Provider | EU option | Premium | Status and source |
|---|---|---|---|
| Anthropic API | None. `inference_geo` accepts only `global` and `us`. Workspace geo is `us` only | US-only is 1.1x. No EU price exists | V. https://platform.claude.com/docs/en/manage-claude/data-residency |
| OpenAI API | Europe (EEA + Switzerland) project, `eu.api.openai.com`, regional storage and processing. Eligibility through sales. Region fixed at project creation. No `store=true` on Chat Completions outside the US | 10% uplift on models released on or after 2026-03-05 | V. https://developers.openai.com/api/docs/guides/data-residency, https://developers.openai.com/api/docs/pricing |
| AWS Bedrock | EU geographic cross-Region inference profile keeps processing in EU Regions. Logs stay in the source Region | Geographic is "standard pricing". Global profiles are about 10% cheaper. Anthropic states regional endpoints carry a 10% premium over global for Claude 4.5 and later | V. https://docs.aws.amazon.com/bedrock/latest/userguide/cross-region-inference.html, https://platform.claude.com/docs/en/about-claude/pricing |
| Google Vertex AI | `eu` multi-region endpoint (`aiplatform.eu.rep.googleapis.com`) and ten European regions. Global endpoint gives no residency guarantee | Claude: regional and multi-region 10% over global (V, Anthropic pricing page). Gemini: non-global about 10% over global on recent models (U, search snippet, the pricing page did not render) | https://docs.cloud.google.com/vertex-ai/generative-ai/docs/learn/locations |

## 16. Batch and prompt caching

| Provider | Batch | Prompt caching | Stacking and caveats | Status and source |
|---|---|---|---|---|
| Anthropic | 50% off input and output. Most batches finish within 1 hour | Write 1.25x (5 min) or 2x (1 h). Read 0.1x, or 0.05x on Opus 5.5 and Sonnet 5.5, or 0.025x on Fable/Mythos 5.1 and 5.2 | Discounts stack. Batch is not ZDR-eligible (29-day retention) | V. https://platform.claude.com/docs/en/about-claude/pricing, https://platform.claude.com/docs/en/build-with-claude/batch-processing |
| OpenAI | About half of Standard (gpt-5.4: 1.25/7.50 vs 2.50/15.00 per 1M). Background mode 30% (2 h) or 40% (8 h) below Standard | Automatic. Cached input 5% to 10% of input (gpt-6.2-sol 0.10 vs 2.00, gpt-5.4 0.25 vs 2.50) | Batches are not ZDR-eligible. Flex is being wound down | V. https://developers.openai.com/api/docs/pricing |
| AWS Bedrock | 50% below on-demand for select Anthropic, Meta, Mistral, Amazon models. Flex tier also 50% off | Claude: explicit checkpoints, 5 min or 1 h TTL, min 512 to 4096 tokens. Per-model read and write rates | Prompt caching is not supported with the batch inference API | V. https://aws.amazon.com/bedrock/pricing/, https://docs.aws.amazon.com/bedrock/latest/userguide/prompt-caching.html |
| Google Vertex AI | 50% off real-time (U, search snippet of the batch docs) | Implicit and explicit caching give 90% off cached tokens on Gemini 2.5 and later. Explicit adds storage cost, default TTL 60 min, min 2048 to 6144 tokens | Cache and batch stack to 95% on Gemini 3 and later (U, search snippet) | Caching V: https://docs.cloud.google.com/vertex-ai/generative-ai/docs/context-cache/context-cache-overview. Pricing page NF (https://cloud.google.com/vertex-ai/generative-ai/pricing returned only a title) |

## Not found

Each `NF` row above names the gap. Pages searched: Checks runs reference (annotation total), fork-edit docs plus one web search (app push to fork), GraphQL pulls reference and auto-merge guide (app auto-merge), webhook best-practices and events pages (ordering), protected-branch and ruleset pages (check that never reports), two Vertex pricing URLs plus one search (price table), the `vcs` registry page (auto-detection).
