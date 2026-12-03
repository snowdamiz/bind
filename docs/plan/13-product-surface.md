# 13. Product surface

This section covers everything a person touches outside the agents themselves: onboarding, sign-in, organizations and roles, keys and tokens, billing, the pages of the web app, settings, and the internal admin console. Each part names the tables, routes and limits an agent needs to build it.

## Bind identity

Use the approved brand assets in `web/design/public/brand/` for sign-in, navigation, and the browser favicon. [The brand guide](../brand.md) specifies the canonical SVGs, their light and dark variants, and how to use them.

## Onboarding reaches a first dashboard in under 15 minutes

The target is a median of under 15 minutes from the first sign-in to the first published dashboard revision. The service records it per project as `time_to_first_dashboard`. Section 17 measures it.

Two tracks run at the same time after the project exists. The repo track builds the call-site index, so shapes are known before the first log (rule 3 in section 2). The SDK track produces the first log. Neither track waits for the other, and no screen waits on a model call.

```mermaid
flowchart LR
  A["Screen 1, sign in"] --> B["Screen 2, create organization and project"]
  B --> C["Screen 3, connect GitHub"]
  B --> D["Screen 4, install the SDK"]
  C --> E["Call-site index and known shapes"]
  D --> F["First log accepted"]
  E --> G["Screen 5, structuring view"]
  F --> G
  G --> H["Screen 6, first dashboard"]
```

| Screen | The user does | Background work | What the user sees while it runs | Budget |
| --- | --- | --- | --- | --- |
| 1. Sign in, `/login` | Clicks "Continue with GitHub" or enters an email address. | `api` creates the user and a session. | Nothing to wait for with GitHub. With email, a "check your inbox" screen that updates by itself when the link is confirmed in another tab. | 0:30 |
| 2. Create, `/new` | Names the organization and the first project. Both fields are prefilled from the GitHub login or the email domain. | `api` creates the organization, the project, one server ingest key and one public ingest key. | No wait. | 0:30 |
| 3. Connect GitHub, `/:org/:project/onboarding/repo` | Installs the read-only GitHub App and picks repos (section 11). Can choose "Connect later". | `worker` downloads the repo, parses it with tree-sitter, writes `CallSite` rows, and `registry` creates templates from skeletons. No model call (section 10, lazy mode). | Live counters for files parsed, logging calls found and shapes known. The first ten call sites appear as rows with file and line. If more than one service is detected, a service mapping form shows the detected path globs for confirmation. | 2:00 |
| 4. Install the SDK, `/:org/:project/onboarding/install` | Picks Node, Swift or OpenTelemetry, copies a snippet that already contains the right ingest key, and runs the app. A local run counts. | `gateway` accepts the first batch. `loader` matches it. | A "waiting for the first log" indicator. When a record lands, the screen shows the record, its `service` and `release`, and whether it matched a shape from the repo index. If nothing arrives in 3 minutes, the screen shows the `bind doctor` command. | 5:00 |
| 5. Structuring, `/:org/:project/onboarding/structuring` | Watches, or leaves. | The structuring agent enriches the shapes that receive traffic, plus the budgeted top set (section 10). Backfill jobs fill `events`. | One row per shape, moving through `known from code`, `enriching` and `published`, with field names as they resolve. Two counters show lines handled by code and model calls made. | 1:30 |
| 6. First dashboard, `/:org/:project/dashboards` | Reads the result. | The dashboard agent runs its blank-slate procedure (section 8). | The run's steps as a checklist: candidates proposed, queries executed, items kept. Pages then appear. The changelog entry says why each item exists. | 2:00 |

The budgets sum to 11:30. They are starting values. Step 4 holds the largest unknown, because it depends on how fast the user can run their own app.

Rules that apply to every screen:

- **Every step can be skipped and resumed.** A `project_onboarding` row holds one status per step. A checklist stays in the sidebar until every step is done or dismissed.
- **Progress is polled, then pushed.** Mesh exposes no public `LISTEN` or `NOTIFY` (research: mesh-lang.md). `worker` writes progress rows to Postgres. `api` polls them once per second for each project that has an open onboarding WebSocket and pushes the changes.
- **Skipping the repo still works.** The project runs on SDK templates and mined templates with lower confidence (section 4). The registry page then shows a banner that says what a repo connection adds.
- **A sample project fills the wait.** Every waiting screen links to a read-only sample project fed by the Node demo app from section 17, so a new user sees a finished dashboard before their own exists.

## Auth is a small system in `api`, backed by Postgres

D11 puts sign-in in Mesh. The design keeps the cryptography to what Mesh has today: `Crypto.random_bytes`, `Crypto.sha256`, HMAC-SHA256 and `Bytes.secure_equals` (research: mesh-lang.md).

| Concern | Design |
| --- | --- |
| GitHub sign-in | The OAuth web flow, against a GitHub OAuth App that is separate from the read-only GitHub App. The scope is `user:email`. `api` sends `state` and a PKCE `code_challenge` with `S256`, and exchanges the code within its 10-minute life (S1). `api` reads `GET /user/emails` and accepts only an address marked `verified` (S2). |
| Why a separate OAuth App | `GET /user/emails` needs the `user:email` scope on an OAuth app token (S2). Keeping sign-in apart leaves the GitHub App with exactly the four read permissions in A7. |
| Email magic link | `api` stores the SHA-256 of a 32-byte random token in `login_tokens`, with a 15-minute expiry and one use. The link completes only in the browser that asked for it, through a nonce cookie (section 14). A request without the cookie consumes nothing, so a mail scanner that fetches the link cannot use it up, and the page tells a person on another device to ask for a new link there. The response to the request form is the same whether or not the address has an account. |
| Sending email | Through a transactional email provider's HTTP API, because Mesh has no SMTP (research: mesh-lang.md). Section 3 leaves the choice of provider to implementation, among those with a US region. The client module is built with sign-in and shared with alert email (section 12). |
| Identities | `identities(user_id, provider, subject, email, email_verified)`. A GitHub sign-in whose verified primary address equals an existing user's verified address joins that user. An unverified address never links. |
| Sessions | An opaque 32-byte ID in the cookie, and its SHA-256 in `sessions`. The cookie is `__Host-bind_session` with `Secure`, `HttpOnly`, `SameSite=Lax` and `Path=/` (S3). Idle timeout 14 days, absolute lifetime 60 days, both starting values shared with section 14. `api` issues a new ID at sign-in and after any role change. A JWT was rejected, because revoking an opaque session is one row delete and `api` reads Postgres on every request anyway. |
| Two origins, one site | The web app is `app.<domain>` and the API is `api.<domain>`, under `/v1/`. They are different origins on one site (section 14), so CORS on the API allows the app origin alone, with credentials. |
| CSRF | `SameSite=Lax` keeps the cookie off cross-site POST requests (S3). `api` accepts a state-changing request only as JSON with an `Origin` header equal to the app origin (section 14). No GET changes state. The WebSocket handshake checks the session cookie and rejects any other `Origin`. |
| Step-up | Deleting a project, rotating a key, changing a redaction rule and changing the billing owner need a sign-in within the past 10 minutes (section 14). |
| Requests without a cookie | A request with `Authorization: Bearer` carries no ambient credential, so it skips the CSRF check. The Stripe and GitHub webhook routes skip it too and are authenticated by their HMAC signatures. |

### Rate limits

Mesh has no built-in limiter (research: mesh-lang.md). Auth limits are low-volume and must hold across `api` nodes, so they are counters in Postgres. API request limits are per-node token buckets in an actor, which makes them approximate across nodes. All values are starting values.

| Limit | Value | Response |
| --- | --- | --- |
| Magic link requests per address | 5 per hour | The same "check your inbox" screen. No email is sent. |
| Magic link requests per client address | 20 per hour | 429 |
| Sign-in confirmations per client address | 10 per 10 minutes | 429 |
| Invitations per organization | 50 per day | 429 |
| API requests per token | 600 per minute | 429 with `Retry-After` |

### Account recovery

There is no password, so there is no password reset. Recovery means reaching the account through a second identity.

| Lost | Path |
| --- | --- |
| Access to GitHub | Sign in with a magic link to any verified address on the account. |
| Access to the email address | Sign in with GitHub, then change the address. The new address must confirm a link. The old address gets a notice. |
| Both, or the only owner left the company | A support case. The requester proves control of the organization's billing email address or of a DNS TXT record on the email domain. The founder approves, and the action is an audit record. `api` refuses to remove or demote the last owner, so an organization never loses its owner by accident. |

### Audit log

`audit_log` is an append-only Postgres table. The database role that `api` and `worker` use has INSERT and SELECT on it, and no UPDATE or DELETE. Each row holds `org_id`, `project_id`, `actor_type` (`user`, `api_token`, `agent`, `system`, `staff`), `actor_id`, `action`, `target_type`, `target_id`, the client address, the user agent, a JSON `metadata` value and `created_at`. `api` writes the row in the same transaction as the change it records. Each row also stores a hash that chains it to the previous row (section 14).

Recorded actions: sign-in, failed sign-in, sign-out, identity link, member invite, role change, member removal, key and token creation, rotation and revocation, every settings change, repo connect and disconnect, parser spec edit, lock and revert, dashboard revert, alert rule change, billing change, data export, deletion request, staff impersonation start and end, and every kill switch flip.

Owners and admins read the log at `/:org/settings/audit` and export it as NDJSON. Rows live for the life of the account (section 2). The same table is the evidence source for the access controls in section 14.

### What is deferred

| Feature | Needs | Until then |
| --- | --- | --- |
| TOTP | HMAC-SHA1, which Mesh lacks (research: mesh-lang.md). A Mesh addition (D21). | An organization can require GitHub sign-in, which puts the second factor under the member's GitHub account. |
| Passkeys | ES256 signature verification. Mesh has no ECDSA P-256 (research: mesh-lang.md). | The same. |
| SSO | OIDC comes first, because it needs only RS256 verification, which Mesh gains for the GitHub App (M24). SAML needs XML signature checks and X.509 parsing, both absent in Mesh (research: mesh-lang.md). | Not offered. |
| SCIM | A JSON API only. It follows SSO. | Owners manage members by hand. |

The trigger for each row is a paying customer that asks for it.

## Organizations own projects, and one table decides every permission

- A **user** is a person with one or more identities.
- An **organization** is the billing and membership boundary. It maps to one Stripe customer.
- A **project** belongs to one organization. It owns ingest keys, the registry, the dashboard, alerts and all ClickHouse rows under its `project_id`.
- A **membership** joins a user to an organization with one role: `owner`, `admin`, `member` or `viewer`.
- A **team** is a named set of members inside one organization.

Project-level access has two modes. A project with `access: org` gives every member their organization role. A project with `access: restricted` is invisible to members and viewers unless a grant names them or their team. A grant carries `member` or `viewer` and can never exceed the person's organization role. Owners and admins see every project.

| Action | Owner | Admin | Member | Viewer |
| --- | --- | --- | --- | --- |
| View dashboards, logs, events, registry, drift, alerts, changelog | Yes | Yes | Yes | Yes |
| Ask in chat, with results that stay ephemeral | Yes | Yes | Yes | Yes |
| Save a chat result, edit, pin or revert dashboard items | Yes | Yes | Yes | No |
| Review, edit, lock or revert parser specs. Merge or split event types | Yes | Yes | Yes | No |
| Create and edit alert rules. Acknowledge and silence incidents | Yes | Yes | Yes | No |
| Dismiss drift findings and suggestions | Yes | Yes | Yes | No |
| Create a personal API token, limited to their own role | Yes | Yes | Yes | Yes |
| Change project settings: retention, redaction, edge mode, autonomy, channels, service mapping | Yes | Yes | No | No |
| Create, rotate and revoke ingest keys and project API tokens. Connect and disconnect repos | Yes | Yes | No | No |
| Create a project. Set project access and grants | Yes | Yes | No | No |
| Invite and remove members, manage teams, change roles below owner | Yes | Yes | No | No |
| Read the audit log and the usage page. Export project data | Yes | Yes | No | No |
| Change billing, budgets, caps and the retention add-on | Yes | No | No | No |
| Grant or remove the owner role. Delete a project or the organization | Yes | No | No | No |

The table above exists once in code, as a map from action to the set of roles. One function, `authorize(principal, action, project)`, reads it, and every `api` handler calls that function before it does anything else. `GET /v1/session` returns the caller's allowed actions per project, and the web app uses that list to hide controls. Hiding a control is a convenience for the user. The handler check is what enforces the table.

## Four credential types, each with one job

| Credential | Prefix | Holder | Can do | Lifetime |
| --- | --- | --- | --- | --- |
| Public ingest key | `bpk_` | Apps on devices. It ships inside the app binary. | Send records for one project, bound to one `service` and `env` (section 14). Read that service's SDK configuration at `GET /v1/config`. | Until revoked. |
| Server ingest key | `bsk_` | Node services, server-side Swift, OpenTelemetry Collectors. | The same two calls. | Until revoked. |
| Personal API token | `bpat_` | One user, on a laptop. `bind login` creates it. | The API, as that user, limited by scopes and by the user's current role. | 90 days by default. Ends when the user leaves the organization. |
| Project API token | `bprj_` | CI. | The API for one project, limited by scopes. Not tied to a person. | No expiry by default. The settings page shows the last use. |

- **Format and storage.** A credential is a prefix, an 8-character key ID, an underscore, and 32 random bytes in base62. The key ID identifies a credential in logs and in the usage page without showing the secret. Postgres holds the SHA-256 of the full value, and the web app shows the value once, at creation.
- **Why two ingest key types.** Neither can read data. Every comparable vendor ships a public write-only key in mobile apps (research: swift.md). The two types differ in what the service assumes. A public key is treated as known to an attacker, so it carries a lower default rate limit and a per-key daily byte cap, and section 14 covers abuse. A server key that shows up from thousands of client addresses raises an alert.
- **Configuration is readable with a public key.** In edge mode `GET /v1/config` returns the signed parser bundle (section 5). A public key gets only the templates of its own `service` (section 14). A person who extracts the key from an app binary can still read those templates, and the edge mode setting says so before a team turns it on for a device app.

| Scope | Grants | Used by |
| --- | --- | --- |
| `registry:read` | Read templates, event types and parser specs. | `bind pull`, `bind test` |
| `registry:write` | Publish spec versions with `origin: user`. | `bind push` |
| `drift:read` | Read drift findings for a commit. | `bind drift` |
| `suggest:read` | Read rewrite suggestions as diffs. | `bind suggest` |
| `logs:read` | Search and tail logs. | `bind tail` |
| `query:run` | Run the query IR and logical SQL under the limits in section 9. | Scripts, the later MCP server |
| `dashboards:read`, `dashboards:write`, `alerts:read`, `alerts:write` | Read and change dashboard revisions and alert rules. | Scripts |

Rotation is create, overlap, revoke. A project holds up to two active keys of each type (section 14). The settings page shows the last use and the bytes of the past 24 hours per key, so an owner revokes the old key when its traffic reaches zero. `gateway` drops a revoked key at its next key-cache refresh, a few seconds later (section 6). An app version that is already on devices keeps its public key forever, so revoking a public key cuts off every shipped version that carries it. Section 14 treats that as a last resort, and the revoke dialog says how much traffic the key still carries.

## Billing meters bytes, and Stripe turns them into invoices

D13 sets one meter, per GB ingested, with AI use included and unlimited seats. Section 16 sets every price and allowance. This section defines the meter, the path to Stripe, and what the customer sees.

### The meter

The billable size of a record is the UTF-8 length of its scrubbed `body`, plus the keys and values of `attrs`, plus `edge.fields` when an SDK parsed the record in edge mode. An object body counts as its JSON text. `tpl` counts only when the record has no `body`. Identity fields, timestamps and IDs are free. The billable size of a record is the larger of its measured size and 200 bytes, because storage cost follows rows while revenue follows bytes, and a stream of tiny records would otherwise cost more than it pays (section 16). One GB is 1,000,000,000 bytes.

The definition is the same for the Node SDK, the Swift SDK, OTLP JSON and OTLP protobuf, so a customer's bill does not change with the wire format. A record that `gateway` rejects is never billed.

Two counters use the one function `billable_bytes(RawRecord)`. They have different jobs.

| Counter | Where | Exact | Used for |
| --- | --- | --- | --- |
| Enforcement counter | In memory in each `gateway` node, per project and per key | No | Rate limits, the daily quota and hard caps. Each node counts alone and reads the ledger a few seconds late, so a cap can be passed by what all nodes accept in that gap. Usage above a hard cap is never billed. |
| Usage ledger | Postgres table `usage_ledger`, keyed by `(segment_id, project_id)` | Yes | Billing, the usage page, spend alerts. |

`loader` writes the ledger rows for a segment in the same fenced finish transaction that marks the segment `done` and advances the watermark. Only records of the durable selected project/batch copy that passed the pinned drop rules and do not match the deletion journal at first finish are billable, subject to the hard cap. Skip duplicate copies and quarantined records. Qualified replay or restore preserves the original ledger charges; later deletion or expiry changes visibility, not those charges. Stop meter close, reconciliation and delivery for affected scope if owner/ledger/watermark completeness is uncertain across Postgres failover (section 6). `gateway` reads the ledger totals with each key-cache refresh, so its enforcement counter never drifts far from the ledger. A daily durable job compares the ledger's record counts per project with eligible clean `template_counts_1m` over the matching scope, accounting for recorded drops, deletion, expiry and repairs, and alerts on an unexplained gap above 0.1%.

### From the ledger to Stripe

1. An hourly durable `worker` job sums the ledger per project for each closed hour into `usage_hourly`. An hour is closed when every shard's exclusive watermark has passed its end by 15 minutes (section 6); pause close during recovery. The usage page, the quota rules of section 12 and the Stripe job all read `usage_hourly`.
2. The job sends one Stripe meter event per organization and hour to `POST /v1/billing/meter_events`, with the value in megabytes as a decimal and the hour as the timestamp (S4).
3. The event's `identifier` is `<org_id>:<hour>`, so a retry cannot report an hour twice (S4).
4. If reconciliation finds ledger rows not yet reported for an hour already sent, they go out as a correction event with the identifier `<org_id>:<hour>:<n>`.

Four Stripe behaviors shape the job (S4). A timestamp must fall within the past 35 days and at most 5 minutes ahead, so an alert fires when the job is 24 hours behind. The endpoint allows 1,000 calls per second per account and one concurrent call per customer per meter, so the job sends each organization's events in sequence. Stripe aggregates meter events asynchronously, so the usage page reads `usage_hourly` and never Stripe. Stripe reports rejected meter events through `v1.billing.meter.error_report_triggered` and `v1.billing.meter.no_meter_found`, and both page the operator, because either one means lost revenue.

### What the customer sees and controls

| Element | Design |
| --- | --- |
| Free allowance | A monthly amount of ingest per organization, set in section 16. An organization with no payment method is on the free plan, and the allowance is a hard cap. |
| AI fair-use cap | Section 16 defines the allowance in units a customer can read. The `llm` module counts use from `llm_calls` per project and purpose. At the cap, chat and on-demand dashboard runs pause until the period resets, and the chat box says when that is. Structuring never pauses for this cap, because the product's core job must keep working. Structuring has its own operator-side budget (sections 10 and 16), and a shape over that budget still parses with its draft spec until the budget resets. Section 15 covers the separate circuit breaker for runaway cost. |
| Usage page, `/:org/settings/usage` | Ingest for the current period by project, service and `env`, as a daily chart with a projected month-end total. AI allowance used, by purpose. Records dropped by SDKs, rejected for size and refused for rate. The retention in effect. |
| Cost per log statement | The usage page ranks templates by bytes, from eligible clean `template_counts_1m` or visible base rows as in section 6, and links each one to its call site. This is a diagnostic breakdown, not the immutable billing ledger. A developer sees which line of code costs the most. |
| Spend alerts | An owner sets a monthly budget. Notices go out at 50%, 80% and 100% of it, and when the projection passes it. These run as quota rules in section 12, on the ledger. Stripe's own usage alert fires once per customer and never again (S5), so it cannot serve a monthly budget. |
| Soft cap | The default for a paying organization. Ingest continues past the budget, and the owners are told. Dropping production logs without being asked is worse than a larger invoice. |
| Hard cap | Optional for a paying organization, always on for the free plan. Past the cap `gateway` answers 429 with the code `quota_exceeded` and the reset time, and the SDK drops and counts instead of retrying. The option `keep_errors` still admits records at error level and above. Usage above a hard cap is never billed, so the cap is a ceiling on the invoice. |
| Daily quota | A spike guard in `gateway`, separate from the caps. The default is 10 times the project's average day over the past week, with a floor for new projects. |
| Payment method and invoices | The owner adds a card on a Stripe-hosted page. The billing page links to the Stripe customer portal for payment methods, invoices and tax IDs (S6). A usage-based subscription cannot be changed in the portal (S6), so the retention add-on is changed in the web app, which calls Stripe. |
| Tax | `api` creates each subscription with `automatic_tax.enabled=true` (S7). Stripe Tax returns zero tax where the business has no registration (S7), so the founder registers where Stripe's monitoring shows a threshold was passed (D12). |

### Stripe webhooks and failed payments

`api` verifies the `Stripe-Signature` header. It computes HMAC-SHA256 over the timestamp, a period and the raw body, compares the result with each `v1` entry in constant time, and rejects a timestamp older than 5 minutes (S8). It stores the event ID in `stripe_events` and enqueues a durable Mesh `Jobs` job in the same transaction (D22), then answers 200. Stripe does not promise event order (S8), so the job fetches the current object from Stripe instead of trusting the payload.

| `billing_status` | Enters when | Effect |
| --- | --- | --- |
| `free` | No payment method, or an owner canceled and the paid period ended. | The free allowance is a hard cap. |
| `active` | A subscription exists and the last invoice is paid. | Soft cap, or the owner's hard cap. |
| `past_due` | `invoice.payment_failed` arrives. Stripe retries up to 8 times within 2 weeks by default (S9). | Nothing is cut. Owners see a banner and get an email at each failure. |
| `unpaid` | The retries are used up. The Stripe account is set to mark the subscription unpaid (S9). | Ingest drops to the free plan's hard cap. Stored data stays readable and expires by its normal retention. |

No billing state deletes data. Deletion happens only on request (section 14).

## The web app is ten areas under one project route

Every project route starts with `/:org/:project`. The URL holds every filter and time range, so any view is a link a teammate can open.

| Area | Route | Shows | Main actions |
| --- | --- | --- | --- |
| Dashboards | `/dashboards/:page` | The pages of the live revision, drawn from the primitives in section 7. | Inspect, pin, edit, move, delete, "ask about this". |
| Logs | `/logs` | A full-page `log_stream`: text search, filters by `env`, `service`, `release`, severity and template, and live tail. A record opens to its parsed fields, its template and a link to the call site at the right commit. | Filter, tail, open the event type, save as an item. |
| Events | `/events`, `/events/:id` | The catalog of event types: volume, fields with types and semantics, entity links, templates, lineage, and a warning when fields spill into `extra`. | Rename, describe, merge, split. |
| Registry | `/registry`, `/registry/review` | Templates and parser spec versions as YAML. The review queue lists new and provisional specs with the content that section 5 defines. | Edit a field, mark PII, lock, reject with a reason, revert. |
| Drift | `/drift` | Findings from pull requests and pushes (section 11). | Open the finding, dismiss, copy the CLI command. |
| Suggestions | `/suggestions` | Rewrite diffs for messy log statements (section 11), and dashboard changes the agent proposed but could not apply to a pinned or user-edited item (section 8). | Copy a diff, apply a dashboard suggestion, dismiss. |
| Chat | `/chat/:thread` | Threads, each answer with its chart, query and sample rows. A side panel opens the same chat on any page. | Ask, save a result to a page. |
| Alerts | `/alerts` | Rules, open incidents, history and silences (section 12). | Create, test-fire, acknowledge, silence. |
| Changelog | `/changelog` | One feed of what agents and people changed: dashboard revisions, spec versions, event type merges, alert rule edits. Each entry has an actor and a reason. | Revert an entry. |
| Settings | `/settings/*` | The project settings in the next heading. | |

Three more areas sit outside a project: `/:org/settings/*` for the organization, `/account` for identities, sessions and personal tokens, and `/new` for onboarding.

Constraints from the Solid 2 ecosystem (research: solid2-frontend.md):

- No headless component kit has a stable Solid 2 release, so the app owns its dialog, popover, menu, tabs and tooltip. Toasts use `solid-sonner`, and forms use `@formisch/solid`. Both support Solid 2. Icons are raw SVG imports, and transitions are CSS.
- Request data loads through the router's `query` and async memos. Live data arrives over the page's WebSocket into a store.
- Spec, SQL and diff views use CodeMirror 6, and long lists use `virtua`. Chat text renders through `marked`, and the HTML passes a sanitizer before it reaches the page.

## Settings change behavior, and each change is an audit record

| Project setting | Values | Takes effect |
| --- | --- | --- |
| Retention | Days for `logs` (default 30) and for `events` (default 396). Longer values need the paid add-on. | Newly pinned units and generations. A longer value can also extend stored rows through the coordinated lightweight update in section 6; unfinished work keeps its pins. |
| Redaction rules | Which detectors the pre-durable scrubber runs, and PII class overrides per field (section 14). | Pre-durable scrubber: new records within the key-cache refresh. Loader and generation preparation: newly pinned policy. Historical PII scope and remedy still need founder approval and qualification (section 14); restrict unverified affected reads and replay rather than treating older pins as safe. |
| Edge mode | `off`, `on` or `strict`. The policy for unmatched records is `send scrubbed` or `send shape and count` (section 5). | When each SDK next fetches `GET /v1/config`. |
| Repos and service mapping | Connected repos, and for each service a repo and path globs. Detected values can be overridden. Custom logging sinks for wrappers that discovery misses (section 4). | The next index run. |
| Agent autonomy | `automatic`, `suggest_only` or `off` for the dashboard agent (section 8). | The next agent run. |
| Notification channels | Email addresses, Slack and signed webhooks (section 12). | At once. |
| Ingest limits | The daily quota, and the per-key limits for public keys. | Within the key-cache refresh. |
| Project access | `org` or `restricted`, and the grants. | At once. |
| Delete project | Owner only. The name must be typed. | The durably recoverable journal commit hides the project's data and invalidates caches and affected rollups at once; if journal completeness is uncertain, visibility stays frozen (section 6). Sections 6 and 14 settle in-flight work and remove data from disk within 30 days. |

| Organization setting | Contents |
| --- | --- |
| Members and teams | Invitations that expire after 7 days, roles, team membership. |
| Sign-in policy | Any method, or GitHub only. |
| Billing and usage | Plan, payment method, invoices, billing email address, monthly budget, hard cap and its `keep_errors` option, and the usage page. |
| Audit log | Filter by actor, action and time. Export as NDJSON. |
| Tokens | Every personal token that can reach the organization, and every project token, with last use. An owner can revoke any of them. |
| GitHub | Installations and the repos each one covers. |
| Support access | `allowed` or `ask first`, for staff impersonation. |
| Data | Export, and the deletion of the organization. |

## The admin console is the operator's view of every tenant

The console is a second build of the same SolidJS codebase, served at `admin.<domain>`. Its routes live in `api` under `/v1/admin/*`. Each one requires a session whose user has `staff: true` and a sign-in within the past 15 minutes. Section 14 adds the network restriction. At launch the founder is the only staff user and signs in with GitHub.

| Page | Shows | Actions |
| --- | --- | --- |
| Tenants | Organizations and projects with plan, `billing_status`, creation date, last ingest, member count and connected repos. | Open a tenant, set a flag override, start impersonation. |
| Usage | Per project per day: bytes from the ledger, loader lag, SDK drops, 429 counts, records by resolution route. | None. |
| Margin | Per project per month: GB ingested, revenue from the Stripe invoice, LLM cost from `llm_calls` by tier and purpose, model calls per million lines, share of lines handled by code, storage and compute cost allocated with the unit costs of section 16, and gross margin. Rows below a margin threshold are marked. This page is the production check on section 16. It shows which customer costs more than they pay, and why. | Open the project's `llm_calls`. |
| Job queues | Per job kind: depth, age of the oldest job, running, retried and failed counts. Mesh `Jobs` supports queue control and pruning (research: mesh-lang.md). | Retry, cancel, pause a queue. |
| Feature flags | `feature_flags` rows with a default and overrides per organization and per project. `api` returns the resolved flags in the session payload. | Edit. Each edit is an audit record. |
| Impersonation | Open and past sessions. | Start one, with a typed reason. End one. |
| Kill switches | The current state of every switch. | Flip one, with a typed reason. |
| Support inbox | Tickets with agent-drafted replies (section 19). | Edit, approve and send. |

Impersonation is read-only. `api` rejects every state-changing request, every key reveal and every chat message made under an impersonation session. A session records the staff user, the organization, the reason, the start and the end, and it expires after 60 minutes. Each request under it writes an audit row with `actor_type: staff`, and the customer's owners see those rows in their own audit log. An organization set to `ask first` must approve each session in the web app.

| Kill switch | Scope | Effect |
| --- | --- | --- |
| `ingest_pause` | Project or organization | `gateway` answers 429 with the code `ingest_paused`. |
| `key_revoke` | One key | The key stops working at the next key-cache refresh. |
| `llm_off` | Global or project | No model call leaves `llm`. New shapes stay provisional with generic field names, as in flow 2 of section 2. |
| `chat_off`, `dashboard_agent_off` | Global or project | The chat box shows a notice. Dashboard triggers are recorded and not run. |
| `backfill_pause` | Global or project | Backfill and re-parse jobs hold; admitted writes must still settle before recovery or cleanup (section 6). |
| `github_sync_off` | Global or project | Webhooks are stored and not processed. |
| `signups_off` | Global | Sign-in works for existing users only, plus invited addresses. |

Each switch is a Postgres row that every process reads on the same refresh as the key cache. The circuit breakers in section 15 flip the same rows, so a manual flip and an automatic one behave the same.

## Build units

| Unit | Size | Depends on |
| --- | --- | --- |
| Sessions, magic links, GitHub OAuth, CSRF, rate limits, the email provider client | L | Postgres schema, the choice of email provider |
| Organizations, teams, roles, `authorize` and the permission table | M | Sessions |
| Audit log | S | Sessions |
| Keys and tokens, with scopes | M | `authorize`, the `gateway` key cache |
| `billable_bytes`, the usage ledger and the enforcement counter | M | `gateway`, `loader` |
| Stripe: customers, subscriptions, meter events, webhooks, billing states | L | The ledger. The founder's Stripe account |
| Usage page, spend alerts, caps | M | The ledger, section 12 quota rules |
| Onboarding screens and progress events | L | Sections 4, 8, 10 and 11 working end to end |
| Web app shell, the ten areas, the app's own UI components | XL | Sections 7 to 12 for each area's content |
| Settings pages | M | Each setting's owning section |
| Admin console, flags, impersonation, kill switches | L | The audit log, `llm_calls`, the ledger |

Founder-only work in this section: the Stripe account and its tax registrations, the registration of the GitHub OAuth App, and every support-run account recovery. One item is bound by wall-clock time. Stripe retries a failed payment for two weeks, so the `unpaid` path cannot be observed on a live account any faster.

## Sources looked up for this section

The research sheets lack these facts. Each was read on 2026-11-26.

| Key | URL | Used for |
| --- | --- | --- |
| S1 | https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps | OAuth web flow, `state`, PKCE `S256`, 10-minute code |
| S2 | https://docs.github.com/en/rest/users/emails and https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/scopes-for-oauth-apps | `user:email` scope, `verified` field |
| S3 | https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie | `__Host-` prefix, `HttpOnly`, `SameSite=Lax` |
| S4 | https://docs.stripe.com/billing/subscriptions/usage-based/recording-usage-api.md | Meter events, `identifier`, the 35-day window, rate limits, error events |
| S5 | https://docs.stripe.com/billing/subscriptions/usage-based/alerts.md | Usage alerts fire once per customer |
| S6 | https://docs.stripe.com/customer-management.md | Customer portal features and limits |
| S7 | https://docs.stripe.com/tax/set-up.md | `automatic_tax.enabled`, zero tax without a registration |
| S8 | https://docs.stripe.com/webhooks.md | Signature scheme, 5-minute tolerance, no ordering promise |
| S9 | https://docs.stripe.com/billing/revenue-recovery/smart-retries.md | Retry defaults, the `unpaid` outcome |
