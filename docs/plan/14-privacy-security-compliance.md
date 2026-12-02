# 14. Privacy, security and compliance

This section defines how customer data is redacted, where it goes, who can read it, how tenants are kept apart, how credentials are held, and what the service can show an auditor. Section 15 covers availability and recovery.

## Redaction runs in four stages, and each stage fails closed

Fail closed means one thing everywhere in this section. A stage either produces redacted output or produces nothing. No stage passes data through when a detector, a rule set or a key is missing.

| Stage | Where | Runs on | On failure |
| --- | --- | --- | --- |
| 1. Edge mode, optional | The SDK, inside the customer's process (section 5) | Records that match a template in the signed bundle, and unmatched records under the project's policy | The SDK sends the record's shape and a count, never the body. |
| 2. Pre-durable scrubber | `gateway`, before the R2 write | Every `body` string, every string leaf of an object body, `tpl.args`, `attrs` values, and `edge.fields` values | The gateway rejects the record and counts it. OTLP clients see it in `partial_success`. If a project's rule set cannot load, the gateway answers 503 with `Retry-After` for that project. |
| 3. Field redaction | `loader`, after the parser spec runs | Each field with a PII class other than `none` | The loader stores the replacement token for that field and counts a redaction error. The raw value is not written. |
| 4. Guard | `llm`, before every model call | The complete serialized request body | The call does not happen. |

### Detectors

Each detector is a linear-time lexer, built like the hole classes in section 5. No detector uses the Mesh `Regex` module, because every `Regex` call locks one process-wide mutex and the cache holds 64 patterns (research: mesh-lang.md). The catalog is implemented three times, in Mesh, TypeScript and Swift, and the conformance suite of section 5 carries vectors for every detector.

| Detector | Group | Recognizes | Stage 2 default |
| --- | --- | --- | --- |
| `private_key`, `jwt` | Secret | A PEM block that begins with `-----BEGIN` and names a private key. Three base64url segments whose first segment decodes to a JSON header. | Always on |
| `auth_header` | Secret | The value after `Authorization`, `Cookie` or `Set-Cookie` | Always on |
| `vendor_token` | Secret | A prefix table. It starts with GitHub's `ghp_`, `github_pat_`, `gho_`, `ghu_`, `ghs_` and `ghr_` (https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/about-authentication-to-github) and Bind's own key prefixes from section 13. The table is data and grows without a code change. | Always on |
| `kv_secret` | Secret | The value of a key named `password`, `passwd`, `secret`, `token`, `api_key` or `authorization`, in `k=v`, `k: v` and JSON forms | Always on |
| `url_credentials` | Secret | The user and password part of a URL | Always on |
| `card`, `us_ssn` | PII | 13 to 19 digits that pass the Luhn check. Nine digits in 3-2-4 groups. | On |
| `email` | PII | An email address | On, with the `hash` action |
| `phone`, `ip` | PII | E.164 and North American phone formats. IPv4 and IPv6 addresses. | Off. `phone` misfires on numeric IDs, and stage 3 handles IP fields by class. |
| `high_entropy` | Guard only | A run of 24 or more base64 or hex characters above 3.5 bits of entropy per character, a starting value to tune | Never at stage 2 |
| `long_digits` | Guard only | A run of 9 or more digits outside a field typed `int` or `float` | Never at stage 2 |

The split between stage 2 and stage 4 is deliberate. A stage 2 mask is permanent, so stage 2 runs only detectors with few false positives. A hex trace ID must survive ingest. A stage 4 false positive costs the model one sample value, so the guard runs every detector, including the PII detectors a project turned off.

### Replacement tokens

A replacement token is `<kind>` or `<kind:tag>`, such as `<secret:jwt>`, `<card>` or `<email:9f2c41d07a3b55e1>`.

- **A token contains no whitespace.** The matcher treats it as one token. A token matches any hole class in the prefix tree. A pseudonym token, one with a tag, is stored as the value of a `string` field. A mask token extracts as no value with a redacted marker (section 5). Without the first rule, a scrubbed value in an `int` hole would send the record to the miner.
- **A tag is a pseudonym.** It is the first 16 hex characters of `HMAC-SHA256(k_server, HMAC-SHA256(k_edge, value))`. The same email gives the same tag inside one project, so distinct counts and joins keep working.
- **Two keys exist per project.** `k_edge` ships inside the signed bundle, so a device can compute the inner hash before the value leaves the process. `k_server` never leaves the service, and the gateway applies the outer hash. A person who extracts `k_edge` from a mobile app cannot reproduce a stored tag. Records from edge mode and from the hosted path get the same tag, by these steps. In edge mode the SDK computes the inner hash and sends an inner token, written `<email:~` followed by the hex of the inner hash and `>`. The gateway recognizes an inner token, applies only the outer hash to it, and writes the final `<email:tag>`. On the hosted path the gateway computes both hashes from the raw value. The loader leaves any field that already holds a token unchanged, so nothing is hashed twice.
- **Search still works.** When a developer searches for an address, the `query` module computes the tag and searches for the token.

### PII class defaults at stage 3

Section 5 gives every field a PII class. The class selects the transform below unless the project overrides it.

| PII class | Default transform | Value in `events` | Span in `logs.body` |
| --- | --- | --- | --- |
| `none`, `pseudonymous_id` | None. A project can choose `hash`. | Stored | Unchanged |
| `email`, `phone` | `hash` | `<email:tag>`, `<phone:tag>` | Replaced with the same token |
| `ip` | `mask` to the /24 for IPv4 and the /48 for IPv6 | Masked address | Replaced with the masked address |
| `name`, `address` | `mask` | `<name>`, `<address>` | Replaced |
| `secret` | `drop` | Not stored | `<secret:field>` |
| `free_text` | `drop` from `events` | Not stored | Kept for the `logs` retention. Replaced with `<free_text>` in every model input. |

The matcher binds each hole to its span, so the loader rewrites the span in `body` in the same pass. R2 `segments` hold the stage 2 output only. Retire eligible payloads 7 days after the load unit is done, not after acceptance; unloaded, quarantined and recovery-needed data follow section 6 and must meet the disposal requirements below. Prepared and frozen sources are also scrubbed under the applicable pinned policy and subject to the deletion and retention rules.

### Retroactive PII changes: policy and qualification still open

Marking a previously stored field as PII is not an ordinary parser correction. The founder must decide the historical scope, permitted treatment (re-redact, suppress or remove), and deadlines for a new or tightened PII classification, including any change to the project's overrides. This is an open decision in the plan's Decisions log. A first-spec or correction backfill can replace only its frozen eligible membership; it does not reach every old event, in particular edge-parsed records (including those with retained text), records whose logs expired before generation open, or records in other live generations. A unit or generation already pinned under the old policy can also have prepared outputs or frozen sources containing the newly classified value. Neither a normal cutover nor an in-place edit of `logs.body` repairs all of those copies.

Until the founder policy and its implementation are qualified, enforce the following fail-closed visibility contract:

- Before acknowledging the accepted classification change, durably record a restriction on potentially affected data in the same transition as the edit and invalidate affected result caches and rollups with it. Until that transition is qualified, do not report that the change or repair succeeded; uncertainty about a committed restriction keeps affected visibility frozen. Use stable scope across versions and generations (section 6); if the affected identities or derived outputs cannot be reliably isolated, withhold the broader template/project scope. Do not return stale data while computing the scope or waiting for a background job. This applies to queries, log viewer/tail, dashboards, chat results and stored frames, alerts, exports, agent inputs and rollup or field-stat reads, not just a newly parsed field. Return unavailable or independently proven safe redacted output, never a result that includes an unverified value; do not return a dirty aggregate containing it as if complete.
- Apply the restriction on admission, recovery and restore as well as reads. Stop affected writes and model inputs that cannot satisfy it. Fence and drain already admitted writes; the restriction must hide any affected output even if an old attempt lands late. Record the restriction under the metadata durability contract of section 6. A restored image or lost cache cannot authorize older visibility or cause a replay of unsafe pinned payloads.
- Do not silently repin an unfinished load, rewrite its original manifest, expand/reselect a frozen membership, or revive expired logs to perform a repair. Keep original record and batch ownership identities and account explicitly for the restriction in settlement and membership checks. If an authorized repair is possible, fence it and persist a distinct repair identity, policy, exact intended replacement membership and verified output/dispositions before admitting changes (section 6). Reconcile pending and published generations, deletion/expiry, ledger and rollup revisions. Ordinary frozen membership remains intact as historical evidence subject to the retention and disposal constraints; it is not authorization to expose or restore unredacted bytes. Do not publish an older pending generation that would reintroduce restricted data.
- The repair design must account for all affected copies, not just current `events`: `logs.body`, arguments and attributes, retained edge fields, units and frozen generation sources even after source-log expiry, R2 segments and quarantine, samples and generated tests, stored results/frames, archives and retained backup chains. A possible component of a repair is to re-parse eligible history under a new version, scrub the affected stored source, remove unsafe samples and regenerate synthetic tests. This is not a chosen comprehensive remedy. Define authorized dispositions for edge or expired-source events and for work that cannot be reproduced safely, including how replay metadata and source disposal remain compatible with retention and deletion obligations. Existing deletion deadlines still apply to deletion requests; this does not set a new PII-repair deadline or extend raw-log retention.

Keep the restriction through crashes, failover, replay and restore. Re-enable visibility only for the scope whose compliance with the approved policy, exact generation/repair membership and current deletion and expiry has been verified on the authoritative target; missing provenance, source or recovery evidence leaves that scope unavailable. Qualify these cases before enabling historical PII edits as repaired history (sections 6 and 17, T10.7). The restriction is an interim safety requirement, not a decision that all historical values must be deleted or that a prospective-only policy is sufficient.

### The guard before a model call

1. **Substitute by structure.** For a sample that matches a spec, the guard replaces every field whose class is not `none` with a typed placeholder. Numbers with class `none` stay, because the model needs magnitudes to infer units.
2. **Run every detector** over samples, code snippets, chat questions and query result summaries.
3. **Filter code by path.** A deny list keeps files such as `.env*`, `*.pem`, `*.key` and `*.tfvars` out of the index and out of every prompt. The secret detectors and `high_entropy` run on every string literal in a snippet.
4. **Verify the final bytes.** The guard scans the serialized request body again with the always-on detectors. One hit blocks the call.

The guard also blocks the call when it throws or exceeds its time budget, when the body exceeds the context cap in section 10, when the project has model processing switched off, when the endpoint allow list is empty, or when the target host is not `us.openrouter.ai`.

| Purpose | What the system does on a block | What the developer sees |
| --- | --- | --- |
| Structuring | The job drops the sample that tripped the detector and retries. It stops when fewer than 3 clean samples remain. The cluster stays provisional with generic field names (section 2). | Rows in the log viewer as usual, and a review item that names the detector and the sample position, never the value. |
| Chat | The `api` process withholds the tool result from the model and tells the model that the result was withheld. | The rows render in chat, because results reach the browser without passing through the model. |
| Dashboard agent | The agent skips the candidate. | Nothing. The run's changelog entry records the skip. |

`llm_guard_blocks_total` counts blocks by purpose and detector. A canary project holds planted fake secrets, and a standing test asserts that no outbound request body ever contains one (section 17). The guard cannot recognize a person's name or a street address inside an unknown shape. Free text of that kind can reach a model under the zero-retention US route. The security page says so.

## What leaves the customer's environment

| Data | Goes to | How long it stays | Who can read it |
| --- | --- | --- | --- |
| Log records | Cloudflare's edge in transit, then `gateway` on OVHcloud US | R2 `segments`: payload retirement 7 days after load, with the section 6 exceptions. `logs` 30 days by default. `events` 396 days by default. Frozen sources and prepared manifests: qualify representation and lifetime against raw-log retention and the backup chain (section 6). Backups up to 38 days after the source row is gone. | Members of the customer's organization, by role. The founder through impersonation with an audit record (section 13). No agent role. |
| Repo contents | The GitHub tarball endpoint, then local disk of the `worker` sandbox unit | Checkout 24 hours. `CallSite` rows, which hold skeletons, hole expression text, paths and symbols, until the repo is disconnected. | Same as above. The sandbox unit holds no other credential. |
| Code snippets sent to a model | `us.openrouter.ai`, then one allow-listed US inference endpoint | Not retained by OpenRouter or the endpoint, subject to the residual risks below. Bind keeps the redacted request and response in `llm_transcripts` for 7 days, or 0 if the project opts out. | OpenRouter and the endpoint, in memory for the call. The founder through audited access. |
| Samples sent to a model | Same route | Same. Stored samples, up to 20 per cluster, are deleted 30 days after the spec becomes `active`. | Same |
| Chat questions and result summaries | Same route | Same. The thread stays in Postgres for the life of the account. | Same, plus the thread's author and project members |
| Alert notifications | The email provider, Slack or a webhook the customer configured | Set by the destination | Whoever the customer gave the channel to |
| Account and billing data | Stripe and the email provider | Life of the account, then Stripe's legal retention | The founder |

## The service is US-first, not US-only

D5a makes the US the launch region. The founder clarified that this means optimized for the US first where applicable. It is not a residency guarantee, and the service makes no US-only promise to customers.

- **Hosts.** ClickHouse, Postgres and the four Mesh processes run in OVHcloud US, which has two sites, Vint Hill, Virginia and Hillsboro, Oregon (research: us-hosting.md).
- **Object storage.** The three R2 buckets are created in the `us` jurisdiction. The jurisdiction is fixed at bucket creation, and the endpoint is `<account>.us.r2.cloudflarestorage.com`. A location hint is not enough, because hints are best effort (research: cloudflare-and-r2.md).
- **Models.** Every call goes to `us.openrouter.ai`. The regional domain fails closed and never leaves the region (research: openrouter-deepseek.md). This costs the Business plan's 8% fee in place of 5.5%. If that plan ever carries a minimum that the service cannot justify, the standard domain with the same US endpoint allow list is the fallback, without the fail-closed guarantee.
- **The edge.** Cloudflare's proxy decrypts a request at the data center nearest the client. A phone in Paris sends its batch to a European data center, which decrypts the batch and forwards it to the US origin. That is accepted.

The security page states where data is stored and processed, which is the US, and says that traffic enters through Cloudflare's network. If a contract ever requires US-only decryption, Cloudflare Regional Services restricts decryption to a region. "United States of America" is a managed region, and the product is an Enterprise add-on bought through Cloudflare sales (https://developers.cloudflare.com/data-localization/regional-services/, https://developers.cloudflare.com/data-localization/region-support/).

## The LLM route

The `llm` module is the only code that holds an OpenRouter key and the only code that builds a request (section 2). All facts under this heading are from `openrouter-deepseek.md`. Every request is a `POST` to `https://us.openrouter.ai/api/v1/chat/completions` with this routing block.

```json
{
  "model": "deepseek/deepseek-v4.1-flash-1017",
  "provider": { "only": ["wafer/us", "morph/fp8", "inference-net/us", "particle-ai/us"], "zdr": true, "data_collection": "deny", "require_parameters": true },
  "response_format": "the JSON schema from section 10",
  "session_id": "a random ID per chat thread"
}
```

| Field | Why it is sent |
| --- | --- |
| `provider.only` | The endpoint allow list, as full endpoint slugs. A provider's base slug would match all of its regions. |
| `provider.zdr` | Zero-retention endpoints only. It can only tighten the account setting. |
| `provider.data_collection` | `deny` removes any provider that stores data non-transiently or may train on it. |
| `provider.require_parameters` | Only endpoints that support every parameter sent, so a structured output is never routed to an endpoint without schema support. |
| `session_id` | Pins a chat thread to one endpoint so the implicit prompt cache applies. It holds no customer identifier. |

The module never sends `provider.order`, because `order` switches off cache sticky routing. It never enables a plugin or a server tool, because zero retention covers provider inference only. Response Healing is a plugin and stays off.

**Endpoint allow list.** Twelve endpoints serve the `fast` model from the US with zero retention. The starting list is the four above. `sail-research/fp4/us` is excluded because it was down at the snapshot. `deepinfra/fp8` and `deepinfra/fp8/priority` are excluded because their P90 speed can pass the 120-second cap of the Mesh HTTP client. `together/us` and `fireworks/us` are spare capacity at about 5 to 12 times the input price. The list is configuration, and only a passing eval run in section 17 changes it.

**Account settings.** The founder sets these once per OpenRouter workspace.

- The Business plan, which `us.openrouter.ai` requires. It carries an 8% fee on credit purchases.
- Privacy set to "ZDR only" for every model group. A self-serve account allows Safety Retention until this is changed.
- Providers that train are denied, private logging is off, and the data discount is off. The account-level allowed providers equal the union of both tiers' lists, and `deepseek` is on the ignored list.
- A guardrail on the workspace default and on every API key: `enforce_zdr_other`, `allow_safety_retention_other` off, and `allowed_data_regions: ["us"]`. Under this guardrail a request to the wrong hostname gets a 403 before any inference, so a code bug cannot route around the region.
- One API key per process and environment, so spend and a leak are attributable.

A daily worker job reads `https://us.openrouter.ai/api/v1/models/<slug>/endpoints` and `https://us.openrouter.ai/api/v1/endpoints/zdr`. It alerts when an allow-listed endpoint disappears, changes a policy flag or changes price.

**Failure behavior.** The module never loosens a routing constraint in response to an error.

| Signal | Meaning | Response |
| --- | --- | --- |
| 503, "no available model provider that meets your routing requirements" | No allow-listed endpoint is up | The durable job retries with backoff. Chat reports that the model is unavailable and still shows query results. |
| 404 or 403 | 404 means the account allow list and `only` do not intersect. 403 means the wrong hostname under the region guardrail. | A configuration error or a code bug. The circuit breaker opens and the founder is paged. |
| 402 | The credit balance is too low | The breaker opens for background purposes and the founder is paged (section 15). |
| 429, 502, 503 with `Retry-After` | Throttling | Honor the header. |
| 200, then a chunk with `error` and `finish_reason: "error"` | The stream failed after commit. OpenRouter does not fail over. | Discard the partial output and retry once. |
| 200, `finish_reason: "length"`, empty content | Reasoning used the whole token budget | Do not repeat the same request. Section 10 sets the reasoning effort and budget for the retry. |

**The `strong` tier.** A model is eligible only if it has a strict zero-retention route on the US domain. Today that is `anthropic/claude-opus-5.5`, `anthropic/claude-sonnet-5.5`, `openai/gpt-6.2-sol` and `moonshotai/kimi-k3.1-pro`. `google/gemini-4-carbon` is not eligible, because its US route is Safety Retention only. `anthropic/claude-fable-5.2` is not eligible, because it has no US zero-retention route. Section 17 picks the model.

**Residual risks.**

- OpenRouter screens all traffic for CSAM in flight, including zero-retention traffic, and may retain flagged content.
- OpenRouter categorizes a small sample of prompts anonymously with a zero-retention model.
- OpenRouter's privacy policy says inputs with personal data "will also be collected by us" and does not restate the no-storage default that its documentation gives.
- The data processing agreement names Google Cloud US regions but has no US-only addendum.
- The zero-retention flags are OpenRouter's record of each provider's policy. Bind cannot inspect a provider.
- In-memory prompt caching at a provider is not counted as retention.
- Three of the twelve US endpoints were degraded or down at the snapshot, and OpenRouter publishes no SLA. Section 15 treats the model route as a dependency that fails often.
- No endpoint of the `fast` model is HIPAA eligible. The terms of service forbid protected health information.

## Tenant isolation at each layer

| Layer | Mechanism |
| --- | --- |
| `gateway` | `project_id` comes from the ingest key, never from the payload (section 6). Rate limits and quotas are per project and per key. |
| R2 `segments` | A segment mixes the projects of one shard. Scope credentials to the section 6 protocol: `gateway` appends and confirms its slots, `loader` reads its shard and conditionally closes streams, and the janitor conditionally retires eligible payloads. No customer-facing path reads a segment. |
| `loader` | One in-process actor per project owns that project's matcher state. Actors share no mutable state (section 2, rule 7). |
| ClickHouse | Only the fenced loader write authority holds `bind_load` INSERT credentials and authorized recovery reads on `rec_seq`; `bind_backfill` has scoped reads, event inserts and lightweight deletes under the same fences (section 6). The user-facing read roles have a row policy on `project_id`, settings constraints, and `throw_on_unmatched_row_policies` (section 6, section 9). Only the `query` module holds those read roles. |
| Postgres | Every tenant table carries `project_id` or `org_id`. Row-level security is enabled and forced on those tables, with a policy that compares the column to a setting the process sets with `SET LOCAL` inside each transaction. The service roles do not own the tables and lack `BYPASSRLS`. A table with no policy denies every row (https://www.postgresql.org/docs/current/ddl-rowsecurity.html). |
| `api` | Middleware resolves session, organization membership and project access before any handler runs. Random IDs are never the access check. For a WebSocket, `api` rejects an upgrade whose `Origin` is not the web app, and the `api` process checks the session at connect and joins one room per project. |
| `llm` and chat tools | One project per request. Prompt assembly takes a project scope, and no example from one project appears in another project's prompt. The project scope of a tool call comes from the session, never from model output. |
| `worker` | One OS process per job attempt (research: mesh-lang.md) and one checkout directory per repository and commit (section 11). |
| SDK bundles | `GET /v1/config` returns the bundle of the key's project only. A public key gets only the templates of its own `service`, so a key extracted from a mobile app does not reveal server-side log statements. |

## Auth, keys, tokens and secrets

### Built-in auth

Section 13 owns the sign-in flows. These are the security requirements on them.

- **Sessions.** An opaque 256-bit token from `Crypto.random_bytes`, stored as a SHA-256 hash. The cookie uses the `__Host-` prefix with `Secure`, `HttpOnly` and `SameSite=Lax`. Starting lifetimes are 14 days idle and 60 days absolute. The token rotates at sign-in and at any role change.
- **Magic links.** A single-use 256-bit token, hashed at rest, valid for 15 minutes. A link completes only in the browser that requested it, through a nonce cookie, so a forwarded or phished link is useless. Starting limits are 5 requests per address per hour and 20 per IP per hour. The response is identical for a known and an unknown address.
- **GitHub OAuth.** The `state` value is bound to a pre-login cookie. The service discards the user access token after it reads the identity.
- **CSRF.** The web app and the API are different origins on one site. The API accepts state-changing requests only as JSON with an `Origin` header equal to the web app's origin, and CORS allows that origin alone.
- **Step-up.** Deleting a project, rotating a key, changing a redaction rule and changing the billing owner require a sign-in within the last 10 minutes. TOTP and passkeys are deferred (section 13), so until then an account is as strong as the user's GitHub account or mailbox.
- **Admin console.** A Cloudflare rule admits `admin.<domain>` only from the founder's fixed addresses, and `api` serves `/v1/admin/*` only on that hostname.
- **Audit log.** The table is append-only. The `api` role can insert and cannot update or delete. Each row stores the SHA-256 of the previous row's hash plus its own content.

### Ingest keys

A server ingest key is a secret. The service stores its hash, shows it once, records its last use, and supports two active keys per project for rotation. A device key is public by design. Every comparable vendor ships a write-only public key and relies on server-side controls, and none requires attestation by default (research: swift.md). An attacker who extracts the key can send data. The attacker cannot read anything. The controls assume the key is known.

| Abuse | Control |
| --- | --- |
| Flooding to exhaust the quota or raise the bill | Token buckets per key and per source IP at `gateway`, and a Cloudflare rate rule in front. A device key has its own daily quota, so a flood cannot starve server ingest. |
| Forged shapes that trigger model calls | A cap on new clusters and new `sdk_template` registrations per key per hour. Records over the cap land in `logs` with `template_id` 0 and start no job. |
| Forged events that skew dashboards | Device keys are bound to one `service` and `env`. The scope filter separates device data from server data. |
| Sudden volume from one key | An alert to the customer when a key exceeds 10 times its trailing 7-day rate. |

Rotating a device key cuts off every shipped app version that carries it, so rotation is a last resort. App Attest is the stronger control. Its verifier needs ECDSA P-256 and X.509 parsing, and Mesh has neither (research: mesh-lang.md, swift.md). It is a post-launch Mesh addition: ECDSA P-256 verification and X.509 parsing in Mesh's `Crypto` (D21).

### GitHub credentials

GitHub calls the App private key "the single most valuable secret for a GitHub App" (https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps). It grants read access to every installed repository.

- **Two worker units.** `bind-worker` runs trusted jobs and holds the key. `bind-worker-sandbox` runs the same binary under another Unix user and serves only the repo fetch and call-site index queues. The sandbox unit holds no key file, no ClickHouse credential and no OpenRouter key. Its Postgres role reaches only the job tables and the call-site tables. Tar unpacking and tree-sitter parse untrusted customer files in native code inside the Mesh runtime, and a parser exploit must not reach the App key.
- **Tokens.** A trusted job mints an installation token scoped to one repository with Contents read, valid for one hour, and passes it to the sandbox job. Code must not assume a 40-character token (research: platform-facts.md).
- **Unpack limits.** The unpack step rejects absolute paths, `..` segments and links that leave the root. It enforces caps on tarball size, file count and expansion ratio.
- **Rotation.** A GitHub App can hold up to 25 private keys, so the worker switches to a new key before the old one is deleted (same URL).
- **Webhooks.** The `api` process verifies `X-Hub-Signature-256` in constant time and needs only the webhook secret (research: platform-facts.md).

### Secret storage and rotation

No secret manager runs at launch. Secrets live as encrypted files in the infrastructure repo. The configuration tool decrypts them at deploy and hands each one to its unit as a systemd credential. A process reads the file from `$CREDENTIALS_DIRECTORY`. systemd keeps credentials in memory that is never swapped and restricts access to the unit's user (https://systemd.io/CREDENTIALS/). Mesh loads each value into its `Secret` type, which is zeroized and cannot cross a mailbox (research: mesh-lang.md). No secret is passed as an environment variable.

| Secret | Held by | Rotation |
| --- | --- | --- |
| GitHub App private key | `bind-worker` | Yearly, and after any host compromise |
| OpenRouter API keys. R2 tokens, one per process and bucket. | `api`, `bind-worker`. `gateway`, `loader`, `worker`. | 90 days |
| ClickHouse and Postgres passwords | Each process, per role | 180 days |
| Stripe key, webhook secrets, email provider key | `api`, `worker` | Yearly |
| `k_server` and `k_edge` per project | Postgres, encrypted | On customer request. Old tags stop matching new ones. |
| Bundle signing key | `api`, as an online key | 90 days, see below |

**Bundle signing.** Section 5 pins one Ed25519 public key in the SDK. A shipped iOS app cannot replace a pinned key quickly, so a leaked signing key would stay trusted for months. The SDKs therefore pin two root keys that the founder holds offline. A root signs an online key with a 90-day validity, and each bundle carries that certificate. Signing the next online key every 60 days is a founder-only task.

## Encryption in transit and at rest

| Path or store | Mechanism |
| --- | --- |
| Client to Cloudflare to `gateway` and `api` | TLS 1.2 or later from the client. TLS with a validated origin certificate from Cloudflare to the Mesh processes, which terminate it themselves (D21). Authenticated Origin Pulls let them accept only requests that carry Cloudflare's client certificate (https://developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/), once the Mesh server can check one (M27). The host firewall admits only Cloudflare's address ranges on 443. |
| Between hosts | TLS on the vRack private network for ClickHouse, Keeper and Postgres, with certificates from an internal CA. The Mesh Postgres driver always verifies TLS (research: mesh-lang.md). |
| To R2, OpenRouter, GitHub and Stripe | TLS through rustls with public roots (research: mesh-lang.md). |
| NVMe on every host | LUKS on the data volumes. Clevis binds each volume to a Tang server on another host, so a volume unlocks at boot only inside the private network (https://github.com/latchset/clevis). A disk that leaves the data center is unreadable. |
| R2 objects | AES-256 with keys that Cloudflare manages, on by default (https://developers.cloudflare.com/r2/reference/data-security/). Cloudflare already sees every record in transit, so client-side encryption of segments would add cost and no protection against Cloudflare. |
| Postgres backups | pgBackRest encrypts on the client with `repo1-cipher-type=aes-256-cbc` (https://pgbackrest.org/configuration.html). |
| Sensitive Postgres columns | ChaCha20-Poly1305, which Mesh has (research: mesh-lang.md). This covers the per-project keys and notification channel secrets. A data key per purpose is wrapped by one key per environment. |

## Supply chain

| Component | Control |
| --- | --- |
| Mesh toolchain | The `vendor/mesh` submodule follows upstream `main` (D19), and each Bind commit records the exact Mesh commit. The founder delegates necessary independently reviewed and qualified in-plan Mesh merges to the coordinator (section 18); the hourly bump still accepts only the qualified upstream commit. CI builds `meshc` from source with pinned Rust and LLVM 21 and caches the toolchain by commit hash (research: mesh-lang.md). |
| C and Rust code inside Mesh | The libraries that Mesh's own modules wrap, such as zstd and tree-sitter, come in through `vendor/mesh` with its committed `Cargo.lock`. CI runs `cargo audit` on `vendor/mesh`. Each Mesh module that wraps one catches panics and returns an error, because a native fault kills the whole process. Bind ships no native code of its own (D21). |
| tree-sitter grammars | The grammar packages in `mesh-lang` pin each grammar by commit. The Swift grammar does not check in `parser.c`, so the package build generates it with a pinned tree-sitter CLI (research: swift.md). |
| `@bind/node`, `@bind/cli` | The SDK has no runtime dependency and no install script, because it runs inside customer processes and its supply chain becomes the customer's. The CLI keeps a lockfile and the smallest dependency set. CI publishes both with npm provenance, which links a package to its source and build (https://docs.npmjs.com/generating-provenance-statements). |
| `Bind` Swift package | Source only (D1a). The core target imports no third-party package. Only the swift-log bridge target imports `swift-log`. |
| Web app | A lockfile, `npm ci --ignore-scripts`, and a content security policy that allows scripts from the app's origin only. |
| CI and agents | Coding agents open pull requests and cannot push to the main branch. Merging needs applicable current qualification, required CI and an independent review under D18. Protected paths (`llm`, `query`, auth, redaction, infrastructure, CI workflows, governance and `mesh.toml` hashes) also require founder authorization: section 18 records standing approval for necessary in-plan changes preserving controls. Changes to security or acceptance requirements and any exception need specific approval. No branch-protection bypass is authorized. Agent credentials do not reach production secrets. |

## Deletion and subject requests

Bind is a processor. The customer is the controller and receives requests from individuals. Bind gives the customer two actions, in the web app and the API.

- **The deletion journal.** Every request is first a row in a journal in Postgres: the project, the filter and the time. The durably recoverable commit hides matching identities on every read path and advances the deletion epoch and affected rollup invalidations atomically. Qualify journal durability and detection of missing committed entries across failover before acknowledging deletion; freeze affected visibility if completeness cannot be established (sections 6 and 15). The loader and backfills apply the live journal to prepared and pinned inputs; it still hides writes admitted before the deletion. The recovery runbook applies the current journal before reopening any restored data (section 15). Preserve stable identity or filter data across parser versions and restores so deletion cannot be undone by replay, expiry of a cache or a cutover.
- **Delete a person.** The customer names an `actor` value, a field value or an email address. A worker job runs a lightweight delete on `events` by `actor` or field filter. It deletes the matching `logs` rows through their `rec_seq`, plus rows whose `body` contains the literal value or its tag. The journal, rather than completion of these mutations, hides the rows at once, including all event generations, cached results and stored chat content. Recompute eligible dirty rollup buckets from visible base rows or bypass them; longer-retention aggregate deletion remains subject to the section 6 qualification. Run physical cleanup under the write fence, with a second pass after previously admitted affected writes are terminal and remaining work cannot admit a match. A lightweight delete alone only hides rows until a later merge (research: storage.md).
- **Removal from disk is batched.** Once a month, one job runs `ALTER TABLE ... APPLY DELETED MASK` for all requests together, which removes masked rows from disk (https://clickhouse.com/docs/sql-reference/statements/alter/apply-deleted-mask). It runs monthly because the mask rewrites every part that holds a deleted row, on the cold volume too, and a person's or a project's rows sit in almost every weekly partition. The job also rewrites affected files in the long-retention archive, removes matching retained preparation and generation source data and stored results, and verifies absence after the second pass. The physical cleanup deadline remains 30 days (section 6); qualify that deadline for retained replay and frozen sources without compromising recovery.
- **Export a person.** The same filter writes an entity timeline to the `exports` bucket.
- **Delete a project.** A journal entry, then fenced lightweight deletion by `project_id`, removal of the project's `exports` prefix and a purge of its customer data in Postgres, followed by the monthly mask job. Preserve the journal and required recovery metadata so old backups or retries cannot restore the project. `segments` objects mix projects; eligible payloads retire 7 days after their unit is done, leaving the slot occupied by a marker. Qualify disposal of matching data in retained payloads under the same deadlines (section 6).
- **Backups.** A ClickHouse backup chain is a monthly full with daily incrementals, and the previous chain is kept 7 days after a new full completes (section 15). The monthly job that removes deleted rows from disk runs just before the monthly full. The deadline for deleted data to leave every backup is 38 days after the delete. Qualify disposal of retained preparation, frozen sources and replay data against that deadline too (section 6). The data processing agreement states the deadline.
- **Receipts.** Every deletion writes an audit log row with the filter, the row counts and the completion time.

## Sub-processors

| Sub-processor | Role | Customer data it handles | Location |
| --- | --- | --- | --- |
| OVHcloud US | Servers | Everything at rest and in processing | Virginia. Oregon for recovery. It lists SOC 2 Type 2 and ISO 27001 for US data centers (research: us-hosting.md). |
| Cloudflare | Proxy, WAF, R2, static hosting | Log records in transit, in plaintext at the edge. Segments, backups and exports at rest. | R2 in the `us` jurisdiction. Edge worldwide. |
| OpenRouter | Model routing | Redacted snippets, samples and chat context | `us.openrouter.ai`. It lists SOC 2 Type 2, with the report behind an access request (research: openrouter-deepseek.md). |
| Inference providers | Model inference | Same as OpenRouter | The US endpoints of `wafer`, `morph`, `inference-net`, `particle-ai`, `together`, `fireworks`, `deepinfra` and `sail-research`, and for the `strong` tier `amazon-bedrock`, `google-vertex` and `azure` |
| Stripe | Billing | Contact and payment data. No log data. | Not researched |
| Email provider, picked at implementation (section 3) | Sign-in links, alert email | Addresses, and alert text that can quote log values | A US region is a selection criterion |

Every provider of a US zero-retention endpoint is listed from the first day, so a change to the allow list needs no customer notice. Adding a sub-processor outside the list gives customers 30 days of notice by email. GitHub, Slack and customer webhooks are not sub-processors. The customer connects them and directs the data.

## Compliance

### What ships at launch

No audit runs until a customer asks. Three things ship.

- A security page that states the facts in this section, including the edge gap and the residual model risks.
- A data processing agreement and the public sub-processor list. Both are founder-only tasks with counsel.
- Terms that forbid protected health information and cardholder data in logs. The `card` detector is a backstop and does not make card data acceptable.

### Controls built from the first commit

Each control below produces evidence as a side effect of normal work. A nightly worker job copies the evidence to an `evidence/` prefix in the `backups` bucket and records each file's SHA-256 in the audit log chain, because R2 has no object lock (research: us-hosting.md).

| Control | How it is built | Evidence | Criteria |
| --- | --- | --- | --- |
| Change management | Every change is a pull request with CI and independent review, with founder authorization on protected paths (standing in-plan authority or explicit approval as defined in section 18). Deploys come from release tags only and still need the applicable operational authorization. | Pull request history, CI logs, the deploy log with artifact hashes | CC8.1 |
| Logical access | Short-lived SSH certificates, no shared accounts, forced commands for the operations agent (section 15) | A quarterly access review export, the certificate log | CC6.1 to CC6.3 |
| Audit logging | The hash-chained audit log | A daily export of the chain head | CC7.2 |
| Encryption | The table above, expressed as configuration in the repo | A nightly configuration check | CC6.1, CC6.7 |
| Vulnerability handling | Dependency audit in CI and a weekly OS patch window | Scan reports, the patch log | CC7.1 |
| Monitoring and incidents | Section 15 | Alert history, incident records, postmortems | CC7.2 to CC7.5 |
| Backup and recovery | Section 15 | Restore drill reports with measured times | A1.2, A1.3 |
| Tenant isolation | The standing isolation test (section 17) | Nightly results | CC6.1, C1.1 |
| Retention and disposal | TTL, deletion jobs | Deletion receipts | C1.2 |
| Vendor management | The sub-processor register and a yearly collection of each vendor's report | The register and the reports | CC9.2 |
| Policies and risk assessment | Short policies in the repo, reviewed yearly by the founder | Signed commits | CC1 to CC5 |

The criteria column uses the numbering of the 2017 Trust Services Criteria. The numbers were not checked against a primary source in this session, so the auditor's mapping wins. The AICPA published exposure drafts of proposed 2027 revisions in November 2026 (https://www.aicpa-cima.com/resources/download/aicpa-exposure-drafts-proposed-2027-soc-2-trust-services-criteria-and-description-criteria), so the numbering can change before an audit starts.

### What triggers the audit, and what is bound by wall-clock time

The trigger is the first prospect whose procurement requires a SOC 2 report, and the founder decides. The evidence store lets the observation window start the day the auditor is signed. One question needs an early answer. A one-person company cannot show a second human approving a change, so ask the auditor in the first call whether an independent model review plus founder approval satisfies change management.

| Step | Size | Bound by |
| --- | --- | --- |
| Choose an auditor and sign | S | Founder only. Auditor scheduling. |
| Readiness review against the controls table | M | Agents prepare. The founder attends. |
| Type 1 report | M | The auditor's fieldwork and report time |
| Type 2 observation window | No work | Wall-clock. Plan for 3 months, an assumption to confirm with the auditor. |
| Type 2 report | M | The auditor's report time |

## A penetration test before public launch

An outside firm tests the service after the private beta's feature freeze. Agents run the standing security tests of section 17 first, so the firm spends its time on what automation misses.

- **Scope.** Ingest with an extracted device key. Cross-organization access through the API. Escape from logical SQL to another tenant's rows. Prompt injection through log content and code content that tries to reach a tool or leak data. Magic link and OAuth flows. The bundle signature chain. The GitHub webhook endpoint. The admin console. Reaching the origin without Cloudflare. Malformed tarballs and protobuf against Mesh's tar reader and protobuf decoder.
- **Exit.** Every critical and high finding is fixed and retested before public launch. The security page offers the summary letter under NDA.
- **Founder only.** Choosing the firm and signing. Lead time and the retest are wall-clock bound.
