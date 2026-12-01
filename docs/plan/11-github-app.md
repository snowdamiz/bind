# 11. GitHub App

This section covers the read-only GitHub App: its permissions and events, installation, authentication, how the `worker` gets code with no git binary, webhook handling, rate limits, the drift workflow, rewrite suggestions, monorepos, and repository lifecycle. Section 4 defines the call-site index that the app feeds. Section 12 defines the notifications that a drift finding sends.

## The app reads and never writes

Decision D6 and assumption A7 fix the permission set. The app holds four repository permissions at read level. It holds no organization permission and no account permission.

| Permission | Level | Calls it allows | Event it unlocks |
| --- | --- | --- | --- |
| Contents | read | Tarball, compare, trees, file contents | `push` |
| Pull requests | read | Pull request metadata and changed-file lists | `pull_request` |
| Deployments | read | Deployments and their statuses | `deployment_status` |
| Metadata | read | Repository name, default branch, visibility | `repository` |

The research marks "Metadata is mandatory and granted automatically" as unverified (research: platform-facts.md). A permission added after install needs approval from every account owner, and the installation keeps the old set until then (research: platform-facts.md). The set is therefore final before the first design partner installs. If GitHub sign-in needs the user's email address from GitHub, section 13 solves that without adding a permission to this app.

| Event | Actions handled | Why the app needs it |
| --- | --- | --- |
| `installation` | `created`, `deleted`, `suspend`, `unsuspend` | Starts, pauses and ends access. GitHub sends it to every app with no subscription (research: platform-facts.md). |
| `installation_repositories` | `added`, `removed` | Follows changes to the repository selection. Also sent by default. |
| `push` | all | A push to a tracked branch starts an incremental index, activates staged specs, and records a deploy marker for projects with no deployment events. |
| `pull_request` | `opened`, `synchronize`, `reopened`, `ready_for_review`, `edited`, `closed` | Starts or closes a drift analysis. `edited` matters only when the base branch changed. |
| `deployment_status` | all | Maps a release to a commit and an environment, and feeds deploy annotations (section 12). The payload carries the `deployment` object (source: S9). |
| `repository` | `renamed`, `transferred`, `archived`, `unarchived`, `privatized`, `publicized` | Keeps names current and stops work on archived repositories. GitHub does not send `deleted` to apps (source: S9). |

The app does not subscribe to `deployment`, `create`, `delete`, or any check, review or comment event. A tracked branch is the default branch plus any release branch named in project settings.

## Installation binds one GitHub account to one organization

1. The user clicks **Connect GitHub** in onboarding or in project settings. The `api` stores a pending-connect row (session, organization, project, a random `state`, 10-minute expiry) and redirects to `https://github.com/apps/<slug>/installations/new?state=<state>`. GitHub accepts `state` on that URL (source: S8).
2. On GitHub the user picks the account and either all repositories or selected repositories. The page before the redirect recommends selected repositories.
3. The app has **Request user authorization (OAuth) during installation** switched on, so GitHub runs the OAuth web flow right after the install and returns the browser to the app's callback URL (source: S7, S13). The request carries a `code` and an `installation_id`. Which other parameters GitHub returns is unverified. The design does not depend on them, because the session cookie finds the pending-connect row.
4. The `api` exchanges the `code` at `POST https://github.com/login/oauth/access_token` for a user access token, calls `GET /user/installations`, and requires that the `installation_id` is in the result (source: S7, S10). GitHub's own guidance demands this check, because anyone can call the return URL with another account's `installation_id` (source: S2). Without the check, an attacker could bind a victim's installation to the attacker's project and read the victim's code. The `api` then drops the user token.
5. The `api` writes `github_installations` with the installation ID as the key and the organization ID as a unique owner. It refuses an installation that another organization already owns.
6. Before it drops the user token, the `api` calls `GET /user/installations/{installation_id}/repositories` with it and stores the repository IDs that this user can reach (source: S10). The repository picker lists only those. An installation token would list every repository in the installation, including ones GitHub would not show this user. The user links repositories to the project and confirms the service mapping. Each link enqueues one `repo.sync` job. A single-repository installation links without a picker.
7. A repository that the connecting user cannot reach is linked only by a member who repeats the authorization step and can reach it. Chat's `search_code` and every code snippet are limited to linked repositories.

Three edge cases:

- **Webhook before redirect.** `installation.created` can arrive first. It writes the installation as `unclaimed`. No job fetches code for an unclaimed installation.
- **Install started on GitHub.** A user who installs from the public app page arrives with no pending-connect row. After sign-in, the web app asks which organization and project to bind.
- **Later changes.** With OAuth during installation selected, GitHub accepts no setup URL and ignores **Redirect on update** (source: S13). The `installation_repositories` webhook is the only signal that the repository selection changed.

These `api` calls to `github.com`, and the sign-in calls in section 13, are the only GitHub calls outside the `worker`.

## Each job attempt creates its own token and stores it nowhere

| Credential | Made by | Lifetime | Held where |
| --- | --- | --- | --- |
| App private key (PEM) | The founder, in the app settings | Until rotated | Secret store (section 14). Only the `worker` loads it. |
| App JWT | RS256 in Mesh's `Crypto` (M24) | 9 minutes | Memory of one job attempt |
| Installation token | `POST /app/installations/{id}/access_tokens` | 1 hour (research: platform-facts.md) | Memory of one job attempt, in a Mesh `Secret` |
| Webhook secret | The founder, in the app settings | Until rotated | Secret store. Only the `api` loads it. |
| User access token | OAuth web flow | 8 hours by default (source: S7) | Memory of one request, then dropped |

- **JWT claims.** `iss` is the app's client ID. `iat` is 60 seconds in the past to absorb clock drift. `exp` is at most 10 minutes ahead (source: S1). Mesh has no RSA PKCS#1 v1.5 signing yet (research: mesh-lang.md), so Bind adds it to Mesh's `Crypto` module (M24).
- **Scope.** Every token request names one repository in `repository_ids` and narrows `permissions` to what the job reads, for example `{"contents":"read"}` for a sync (research: platform-facts.md). A leaked token then reads one repository for at most one hour.
- **No token cache.** Each durable job attempt is a fresh OS process (research: mesh-lang.md). The attempt creates its token, and the token is gone when the process exits. No token reaches Postgres, job arguments or logs. A job that runs past 50 minutes creates a new one.
- **Token format.** GitHub is rolling out a `ghs_APPID_JWT` format, so a token is no longer 40 characters (research: platform-facts.md). No code checks a token's length or shape. The scrubber's GitHub-token detector in section 14 matches the `ghs_` and `ghu_` prefixes up to the next character outside the token alphabet.

## The worker gets code over HTTPS with no git binary

Mesh has no subprocess API and no tar or gzip support (research: mesh-lang.md). The `worker` therefore uses three REST calls, and Bind adds streaming gzip, a tar reader and streamed file writes to Mesh (M21, M25, M8).

| Operation | GitHub calls | Used when |
| --- | --- | --- |
| Full sync | `GET /repos/{owner}/{repo}/tarball/{sha}` | A repository is linked, a compare is too large, a branch was force-pushed, or the indexer version changed |
| Incremental sync | `GET /compare/{indexed}...{head}`, then `GET /contents/{path}?ref={sha}` per changed source file | A push to a tracked branch |
| Pull request read | `GET /pulls/{n}/files`, then contents per changed source file | Drift analysis |
| Single file read | Contents at a commit SHA | `read_code` (section 10) and `search_code` (section 9) |
| Path listing | `GET /git/trees/{sha}?recursive=1` | Service detection, and the fallback for a repository too large to download |

Every call names a commit SHA, never a branch, so each `CallSite` row ties to an exact commit.

Full sync runs in these steps:

1. The `worker` calls the tarball endpoint with redirects off and reads the `Location` header. The link for a private repository expires after five minutes (research: platform-facts.md), so the download starts at once.
2. `Http.stream_bytes` delivers the archive in 8 KiB chunks. The callback feeds each chunk to Mesh's streaming gunzip and tar reader, which hand back one entry at a time. The job writes each kept file with streamed file writes. The archive never sits in memory whole, because a buffered response caps at 64 MiB (research: mesh-lang.md).
3. The stream callback has no error channel yet (M6, research: mesh-lang.md). The tar reader keeps the first error, the callback returns `"stop"`, and the job reads the error when it closes the reader.
4. The indexer of section 4 parses the checkout and writes `CallSite` rows.

The unpack step enforces these limits. They are starting values.

| Limit | Value | Reason |
| --- | --- | --- |
| Files kept | Extensions `.ts`, `.tsx`, `.mts`, `.cts`, `.js`, `.jsx`, `.mjs`, `.cjs`, `.swift`, plus `package.json`, workspace files, `Package.swift`, `bind.yaml` and the README | Only these feed the index, the service mapping and the app profile |
| Directories skipped | `node_modules`, `dist`, `build`, `.build`, `Pods`, `Carthage`, `DerivedData`, `vendor` | Third-party and generated code |
| File size | 1 MiB | A larger file is a bundle or generated code |
| Totals | 50,000 files, 2 GiB written | Bounds disk use per checkout |
| Entry types | Regular files only. An entry with `..`, an absolute path, a symlink or a hard link is skipped. | Blocks writes outside the checkout directory |

The Mesh HTTP client caps total request time at 120 seconds, and whether that cap cuts a long stream is unverified (research: mesh-lang.md). A cut stream is a retryable failure. After three failures the repository switches to the tree listing plus per-file reads, spread across rate-limit windows.

Incremental sync falls back to a full sync when the compare reports 300 changed files, which is the response cap (source: S3), or more than 200 changed source files.

Checkouts live at `checkouts/<repository_id>/<sha>/` on the worker's local disk. An hourly `repo.sweep` job deletes any checkout older than 24 hours. A checkout is a cache. An attempt can run on another machine, so a job that misses a file reads it again through the contents call.

## Jobs read state from the API, not from the webhook payload

GitHub marks a delivery failed after 10 seconds, never retries, and promises no ordering (research: platform-facts.md). The handler therefore does little, and every job reads current state from the API.

1. Cloudflare sends `POST /v1/webhooks/github` to the `api`.
2. The `api` computes `Crypto.hmac_sha256_tag` over the raw body with the webhook secret and compares it to `X-Hub-Signature-256` with `Bytes.secure_equals`. A mismatch returns 401 and increments a counter.
3. The `api` reads the event name, the delivery ID, `action`, the installation ID, the repository ID, and a few identifiers per event: the ref and head SHA of a push, the number of a pull request, the ID of a deployment. It stores no commit message, author name or email.
4. In one Postgres transaction, the `api` inserts into `github_deliveries` with `ON CONFLICT (delivery_id) DO NOTHING` and enqueues the job. The durable `Jobs` runtime supports transactional enqueue (research: mesh-lang.md). A duplicate delivery inserts nothing and enqueues nothing.
5. The `api` returns 202. The target is P99 under 300 ms.

| Event | Job | Uniqueness key | What the job reads first |
| --- | --- | --- | --- |
| `push` to a tracked branch | `repo.sync` | repository | The branch head, so several pushes cost one run |
| `pull_request` | `drift.analyze` | repository and pull request number | The pull request's current head, base and state |
| `deployment_status` | `release.record` | deployment ID | The deployment's SHA, environment and latest status |
| Lifecycle events | `github.lifecycle` | installation | The installation and its repository list |

Because a job reads state and converges on it, a late or repeated delivery is a no-op.

Two scheduled jobs close the gaps:

- **`github.redeliver`, every 15 minutes.** It calls `GET /app/hook/deliveries?status=failure` with the app JWT and requests redelivery through `POST /app/hook/deliveries/{delivery_id}/attempts` for any `guid` that `github_deliveries` lacks, at most three times per `guid` (source: S5). A redelivery keeps the same delivery ID, so step 4 still deduplicates (research: platform-facts.md).
- **`github.reconcile`, daily per installation.** It lists repositories, compares each tracked branch head with the last indexed SHA, lists open pull requests, and enqueues what is missing. It covers events GitHub never creates, such as a push of more than 5,000 branches, and an outage longer than the redelivery window. The research gives that window as 3 days, unverified (research: platform-facts.md).

A GitHub payload can reach 25 MB, and the Mesh server rejects a body over 1 MiB until the configurable limit lands (M2, research: mesh-lang.md, platform-facts.md). The `api` then sets 25 MB on this route only. Until then, the server answers 413 to an oversized delivery. `github.redeliver` does not ask for it again. It reads `event` and `repository_id` from the failed delivery's record and enqueues the matching job, which needs only those identifiers.

## The worker stays inside GitHub's rate limits by design

An installation gets 5,000 requests per hour, plus 50 per repository above 20, up to 12,500. Secondary limits are 100 concurrent requests and 900 points per minute, where a GET costs 1 point (research: platform-facts.md).

- **Tarball first.** A full sync of a 3,000-file repository costs one API request. Reading it file by file would cost 3,000.
- **Four slots per installation.** An attempt takes one of four Postgres advisory-lock slots for its installation before its first GitHub call. GitHub advises serial requests (source: S6), and four is far below the limit of 100.
- **Pacing.** An attempt sends at most 10 requests per second, which is 600 points per minute.
- **A shared budget row.** Attempts write `x-ratelimit-remaining` and `x-ratelimit-reset` to `github_budget` every 25 calls and at exit. Background jobs (full sync, reconcile, suggestions) stop below 1,000 remaining and reschedule for the reset time. Interactive reads for chat and for the structuring agent may spend down to 100.
- **Conditional requests.** `github.reconcile` sends `if-none-match` with stored ETags. A 304 does not count against the primary limit (source: S6).
- **On 403 or 429.** The attempt ends and the job reschedules after `retry-after`, or at the reset time, or after one minute with exponential backoff (research: platform-facts.md). It never retries in a loop inside the process.

A push or a pull request update costs about 20 requests when 15 source files changed. The 4,000 requests above the background floor therefore cover about 200 such events per hour for one installation.

## Drift analysis runs on every pull request with read access only

Drift is a change to a logging call that changes what the registry, a dashboard item or an alert rule will receive. The analysis is static. It never builds or runs the code.

1. A `pull_request` event enqueues `drift.analyze`. A newer head SHA supersedes a running analysis, because each attempt checks the current head before it publishes.
2. The `worker` lists the changed files, 100 per page and at most 3,000 in total (source: S4). It keeps source files inside a mapped service. If none remain, it publishes an empty report and makes no further call.
3. It indexes each kept file at the head commit with Mesh's tree-sitter module. It takes the base call sites from the index at the merge base, and indexes those files at the merge base when the index lacks that commit.
4. It pairs base and head call sites per file. Equal skeleton hashes pair first. Then call sites in the same enclosing symbol pair by the token similarity of section 4, above 0.5 as a starting value. A file with status `renamed` pairs through `previous_filename` (source: S4). What is left is added or removed.
5. It classifies each pair into the findings below.
6. It resolves impact. Each base call site maps to its `Template`, its `EventType` and its fields. A reference index, written when a dashboard revision or an alert rule is saved, returns every `ItemSpec` and alert rule that uses those IDs.
7. It stages a parser spec for each changed or added skeleton. When every hole expression of the base survives, the fields carry over by expression text with no model call. Otherwise the structuring agent of section 10 writes the spec, for at most 10 skeletons per pull request and only for event types with traffic in the last 30 days. Tests come from the skeleton (section 5). A staged spec sits in `staged_specs`, keyed by repository, service and skeleton hash. It is not a `ParserSpec` version yet.
8. It writes the `drift_reports` row for the head SHA. The drift inbox shows it, and a finding at or above the project's notify level opens an incident through the `drift` rule of section 12.

### Each finding gets one of three levels

| Finding | Detected when | Effect on the registry when it lands | Level |
| --- | --- | --- | --- |
| `callsite_added` | A head call site has no pair | A new known shape. The model enriches it on first traffic (section 10). | `info` |
| `reworded` | Literals differ, hole expressions are equal | A new `Template` under the same `EventType`. Fields keep their IDs. | `info` |
| `field_added` | A head hole has no base counterpart | A new field on the event type | `info` |
| `field_changed` | A hole's expression or type hint differs | The agent decides. A rename keeps the field ID. A new type or unit makes a new field (section 5). | `breaking` if a new field replaces a referenced one, else `info` |
| `field_removed` | A base hole has no head counterpart | The field stops receiving data from new releases | `breaking` if referenced, else `warning` |
| `callsite_removed` | A base call site has no pair | The template goes quiet as old releases retire | `breaking` if it is the last template of a referenced event type, else `info` |
| `severity_changed` | The logger method changed level | Records arrive with a new severity | `warning` if an alert rule filters this event type on severity |
| `became_dynamic` | The head skeleton has no literal segment | Records fall to the miner with lower confidence | `warning` |
| `pii_added` | A new hole's expression matches the PII catalog of section 14 | The staged spec carries the PII class and its redaction | `warning` |

"Referenced" means that an `ItemSpec` in the live dashboard revision or an enabled alert rule uses the ID. An event type named under `protect` in the drift policy is always treated as referenced.

### Staged specs activate when the commit lands

1. A `push` to a tracked branch runs the normal incremental sync.
2. For each new skeleton, the registry looks up `staged_specs` by repository, service and skeleton hash. A squash or a rebase changes commit SHAs and leaves skeletons intact, which is why the key is the skeleton hash.
3. A hit publishes the `Template` and the `ParserSpec` through the publish gate of section 5, with `source.valid_from_commit` set to the landed commit and `status` set by the thresholds of section 10.
4. The loader takes the new snapshot within seconds. The first record of the new release matches by table lookup or in the prefix tree. No new-shape job runs and no model call waits on live traffic.
5. A `deployment_status` event later marks the report `deployed`. The live check of section 5 then confirms the match rate on real records.

A staged spec for a pull request that closes without a merge expires after 14 days. The inbox states are `open`, `acknowledged`, `landed`, `deployed`, `closed` and `superseded`. From an inbox entry a developer can accept the proposed item repairs (they arrive as suggestions under section 8), correct a field mapping, acknowledge the impact, or open the pull request on GitHub. The pull request author gets the notification when their GitHub account is linked to a user. Otherwise it goes to the project's drift channel.

### The `bind drift` command puts the result in the team's own CI

A team that wants a status on the pull request adds one job to its own workflow. The job runs with the team's token, so GitHub shows it as a normal check and the app still holds no write permission.

- **What it does.** The command asks `GET /v1/projects/{project}/drift` for the report of a repository and head SHA. The service answers 200 with the report, 202 while the analysis runs, or 404 when it knows no such commit. The command polls every 3 seconds.
- **Which commit.** In GitHub Actions, `GITHUB_SHA` on a `pull_request` run is the merge commit, not the head (source: S11). The command reads `pull_request.head.sha` from the event file.
- **Output.** `--format github` prints one `::warning file=,line=,title=::` or `::error` workflow command per finding and appends a Markdown table to `GITHUB_STEP_SUMMARY`, which holds 1 MiB per step (source: S12). GitHub renders the commands as annotations on the run. `--format json` prints the report.
- **Forks.** GitHub passes no secrets to a workflow run from a fork (source: S11). The command detects the fork in the event file, prints a notice, and exits 0. Maintainers see the result in the inbox.

| Exit code | Meaning |
| --- | --- |
| 0 | No finding at or above the fail level, or a skipped fork run |
| 1 | At least one finding at or above the fail level |
| 2 | Bad arguments or an invalid `bind.yaml` |
| 3 | Missing, invalid or under-scoped project API token |
| 4 | No report before the wait time ran out, with `--on-timeout fail` |
| 5 | The service failed or was unreachable, with `--on-error fail` |

| Option | Values | Default |
| --- | --- | --- |
| `--fail-on` | `breaking`, `warning`, `never` | `breaking` |
| `--wait` | A duration | `120s` |
| `--on-timeout`, `--on-error` | `pass`, `fail` | `pass` |
| `--strict` | Sets both of the above to `fail` | Off |
| `--format` | `text`, `json`, `github` | `github` inside GitHub Actions, else `text` |
| `--repo`, `--head`, `--base` | Explicit values for other CI systems | Read from the CI environment |

The defaults pass on timeout and on error, so an outage at Bind never blocks a merge. Policy also comes from the `drift` block of `bind.yaml`. The command reads that block from the base branch, so a pull request cannot weaken its own check.

## Where the brief's pull-request features live now

| Feature in the brief | Write access it needed | Where it lives now |
| --- | --- | --- |
| Parser and typed schema delivered as a pull request | Contents and Pull requests write | The registry and the review queue (section 5). `bind pull` exports specs and types. `bind push` in the team's CI makes the repository the source of truth. |
| Drift check as a check run with annotations | Checks write | Analysis from read-only webhooks, the drift inbox, notifications, and `bind drift` in the team's CI |
| Parser update that merges with the code change | Contents write, plus auto-merge and ruleset setup | Staged specs that activate when the commit lands (D7). No merge step exists, so the CODEOWNERS, required-review and bypass-list work in the research disappears. |
| Structured-logging rewrites as pull requests or suggestion comments | Contents or Pull requests write | Suggested diffs in the web app and `bind suggest --apply` |

Two things are lost. A team that does not add the CLI sees nothing inside the pull request, and no suggestion applies with one click on GitHub. In return the install screen lists read access only, no branch rule needs changing, and a parser applies in seconds.

## Rewrite suggestions are diffs that the developer applies

A suggestion is a unified diff against one file at one blob SHA, with a reason and an expected effect.

| Kind | Trigger | Rewrite |
| --- | --- | --- |
| `capture_template` | A high-volume call site whose records arrive as finished strings | Use the SDK's tagged template in Node or `Bind.log` interpolation in Swift, so each record carries its template and call site |
| `split_holes` | Two holes with no literal between them, or a `rest` hole that holds several values | Add delimiters, or move the values to an object |
| `name_event` | A message with no literal segment | Add a constant event name and pass the values as an object |
| `drop_secret` | A hole whose field has PII class `secret` | Remove the value or log a keyed hash |
| `split_template` | Two call sites share one skeleton | Add a literal that tells them apart |

- **Generation.** A syntax rewrite in plain code produces `capture_template`. The `fast` tier writes the other kinds through the `llm` module and its redaction guard.
- **Validation.** The patched file must parse with Mesh's tree-sitter module and add no error node. The diff may touch only the logging statement and one import line. The new skeleton must keep every hole expression of the old one. The analysis never compiles code (section 4), so a suggestion can still fail type checking. The page says so.
- **Budget.** A project shows at most 20 open suggestions, ranked by the call site's record volume over 7 days. A dismissed pair of call site and kind is not proposed again.
- **Apply.** The web app offers **Copy diff** and **Copy as agent prompt**, since developers hand such fixes to coding agents (research: market-and-pricing.md). `bind suggest --apply` hashes each working-tree file as git does, applies a diff only when the hash equals the suggestion's blob SHA, and reports every skip. It never stages, commits or pushes. `--id`, `--path` and `--dry-run` narrow it.
- **Closing.** After a push, a call site that shows the suggested skeleton marks the suggestion `applied`. A changed blob that the diff no longer fits marks it `stale`.

## Monorepos map services to paths

GitHub scopes an installation per repository, never per path (research: platform-facts.md, unverified). Path scoping is the service mapping. Each entry maps one `service` value, as records carry it, to path globs in one repository. The mapping resolves a record's relative `callsite.file` to a repository path, and it decides which changed files a drift analysis keeps.

The mapping comes from three sources, in rising priority: detection from workspace files and `Package.swift` (section 4), project settings in the web app, and an optional `bind.yaml` at the repository root.

```yaml
version: 1
services:
  - name: checkout-api
    paths: ["services/checkout/**"]
  - name: ios-app
    paths: ["apps/ios/**"]
ignore: ["**/__generated__/**", "**/*.test.ts"]
drift:
  fail_on: breaking
  notify: breaking
  protect: ["order.paid"]
  fork_pull_requests: analyze
```

The app reads `bind.yaml` on every sync that changes it. Keys the file sets show as read-only in settings. An invalid file keeps the last valid mapping and raises an error in settings. Following the Dependabot pattern, the file lists directories relative to the repository root (research: platform-facts.md).

## Lifecycle events stop work and delete code-derived data

| Situation | Signal | Behavior |
| --- | --- | --- |
| Pull request from a fork | The head repository ID differs from the base | Deterministic analysis only. No model call, no staged spec, no author notification. Reading a fork's head commit through the base repository is unverified. If it fails, the analysis runs at merge. `fork_pull_requests: ignore` skips it. |
| Archived | `repository.archived` | Sync and drift jobs stop. The index and specs stay, since deployed code still logs. `unarchived` resumes. |
| Renamed or transferred | `repository.renamed`, `repository.transferred` | Every row keys on the numeric repository ID. Only the display name changes, and source links use the current name. |
| Visibility changed | `privatized`, `publicized` | No change. The service treats every repository as private. |
| Deleted | No event reaches an app | The first 404, or absence from the daily list, unlinks it as below. |
| Removed from the installation | `installation_repositories.removed` | Jobs cancel. The `worker` deletes code-derived data within 24 hours. |
| Suspended | `installation.suspend` | Jobs pause and data stays. `unsuspend` runs a reconcile. |
| Uninstalled | `installation.deleted` | Jobs cancel. The `worker` deletes checkouts at once and code-derived data within 24 hours. |

Code-derived data is the `CallSite` rows, staged specs, the code excerpts in drift reports, suggestions, and the app profile of section 8. Templates, parser specs with their evidence, event types and dashboards stay, because they are the project's own data and logs keep arriving. New shapes then take the sample-only path of section 4. Deleting the project removes the rest (section 6).

## The app is not listed on GitHub Marketplace at launch

Users install from the app's public page, which needs no listing (research: platform-facts.md, unverified). Three verified rules make a listing a poor fit. A free listing is not allowed when the service is sold elsewhere. A paid listing needs 100 installations and a verified publisher. Marketplace plans are flat or per unit, which cannot carry a per-GB meter, and GitHub keeps 5% (research: platform-facts.md). The question reopens after 100 installations.

## Build units

| Unit | Size | Depends on |
| --- | --- | --- |
| Spike: the unverified GitHub facts above (return parameters, fork head reads, long streams) | S | A registered test app |
| RS256 in Mesh, the app JWT and installation tokens | S | M24 in Mesh |
| Webhook endpoint, `github_deliveries`, job routing | S | The `api` route, durable `Jobs` |
| Install flow, claim check, repository picker | M | Sessions (section 13) |
| Streamed unpack and full sync | M | M8, M21 and M25 in Mesh |
| Incremental sync, sweep, budget row and slots | S | Full sync, the indexer (section 4) |
| `github.redeliver` and `github.reconcile` | S | Webhook endpoint |
| Drift analyzer, reference index, reports | L | The index (section 4), sections 7 and 12 |
| Staged specs and activation | M | Drift analyzer, section 10, the publish gate |
| Drift inbox and notifications | M | Drift analyzer, section 12 |
| `bind drift` and its endpoint | S | Drift analyzer, project API tokens (section 13) |
| Suggestions and `bind suggest` | L | Sections 4 and 10 |
| `bind.yaml` and lifecycle cleanup | S | Incremental sync |

Only the founder can register the app under the company's GitHub organization, set its name, URLs, permissions and events, and generate the private key and the webhook secret. Nothing in this section waits on wall-clock time.

## Sources read for this section

| Key | Page |
| --- | --- |
| S1 | https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app |
| S2 | https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/about-the-setup-url |
| S3 | https://docs.github.com/en/rest/commits/commits |
| S4 | https://docs.github.com/en/rest/pulls/pulls |
| S5 | https://docs.github.com/en/rest/apps/webhooks |
| S6 | https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api |
| S7 | https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app |
| S8 | https://docs.github.com/en/apps/sharing-github-apps/sharing-your-github-app |
| S9 | https://docs.github.com/en/webhooks/webhook-events-and-payloads |
| S10 | https://docs.github.com/en/rest/apps/installations |
| S11 | https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows |
| S12 | https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands |
| S13 | https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app |
