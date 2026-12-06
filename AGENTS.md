# Bind Agent Guide

Operating rules for agents working in the `bind` repository. Every rule here derives from [docs/plan/18-roadmap.md](docs/plan/18-roadmap.md), [docs/plan/21-task-breakdown.md](docs/plan/21-task-breakdown.md), [docs/plan/03-tech-stack.md](docs/plan/03-tech-stack.md), and [docs/plan/17-testing-evaluation.md](docs/plan/17-testing-evaluation.md). Decision IDs refer to [docs/plan.md](docs/plan.md).

## 1. How to run a task

1. **One task, one pull request.** Take a single task from `docs/plan/21-task-breakdown.md` unless it explicitly splits across models or fans out. Sizes are `S` (one small change), `M` (feature with tests), and `L` (linked changes in one reviewable unit); split anything larger.
2. **Read only the sections your task needs.** Read the plan section named in the epic heading before writing code (and `docs/plan/02-architecture.md`, `05`, `06`, or `07` when touching core shapes). Do not load the entire plan into one brief.
3. **Stay inside your track's directories.** Do not edit another track's files without coordinating via the `shared` label (sections 4–5).
4. **Done rule.** A task is done only when its check has run against the real artifact and the pull request links the evidence: a test run, a log line, a screenshot, or a report file (`docs/gates/<name>.md`). A passing compile is not a check.
5. **Dogfood Mesh and verify pure logic.** Fix Mesh defects as part of the task that finds them (section 6). Add laws or proofs for new pure decision logic in the same PR, and keep its regression tests (section 8).

## 2. Parallel execution and integration queue

The coordinator maximizes verified work landed on the default branches, within the integration capacity in section 18:

1. **Start eligible tasks as capacity permits.** Phases and epics are dependency sets, not gates. Do not wait for unrelated work, but respect the integration queue.
2. **One subagent, one task, one worktree.** Every subagent runs in its own isolated worktree and branch. Subagents never share a checkout.
3. **Fan out explicitly parallel tasks.** Tasks marked "one task per kind", "per primitive", or "per tool" spawn one subagent each (e.g., 10 query kinds, 18 primitives, 10 chat tools in parallel).
4. **Split two-model tasks at the directory boundary.** A task tagged with two models runs as two parallel subagents and two pull requests against the fixed plan contract. The first model named owns the task's check.
5. **Build against contracts before the other side exists.** Sections 5, 6, and 7 fix the data shapes. Web tasks start against API stubs; SDK tasks start against a fake gateway.
6. **Verify and finish first.** Before starting each work unit, name its finite acceptance check, merge scope, real dependencies, and terminal stop conditions (pass, failure with a handoff, or a named hold). Finishing, fixing findings, reviewing, qualifying, publishing, and merging are progress. Repeated status reports or deeper unpublished branches are not. Run checks and independent review promptly; start more only if integration capacity remains.
7. **Stop unproductive loops.** Repeat a gate only on new evidence or a changed relevant root. Add a proof stage only for new evidence or a necessary dependency. Retry an infrastructure failure only with evidence that the failed prerequisite has recovered. Keep the two-failure restart and fresh independent review rules unchanged.
8. **Replace stalled subagents.** If a subagent makes no observable progress for its task size, stop it and launch a replacement with the full brief.
9. **Never block on founder-only or wall-clock steps.** Request founder steps on day one and start wall-clock measurements as early as inputs allow, without holding unrelated work.

### Queue and merge rule (section 18)

- Count all open in-plan PRs (including drafts, stack layers and automated D19 bumps) across Bind, Bind-OSS and Bind-related Mesh work. Default maximum: 10, with one slot reserved for the hourly bump. At or above the limit, drain existing PRs before publishing new ones. Only explicitly requested governance changes or necessary blockers that unlock the queue may exceed it, with a recorded reason. Keep unpublished work isolated with a handoff. D19 still checks hourly; while draining an inherited backlog, the required single bump candidate is an indispensable-blocker exception. Do not accumulate multiple active bump PRs; keep all qualification and fix-forward checks.
- Publish an independently useful merge scope as soon as its exact source has independent review (where required) and ordinary pre-PR qualification, against current main or its real dependency base and within the existing queue and CI rules. Run all required actual PR-event checks. Do not start another speculative descendant because its predecessor cannot merge. When blocked from publication, push finished independently reviewable source to a topic branch when appropriate for review or CI, and preserve the handoff.
- Merge eligible in-plan changes in dependency order as soon as fresh independent review and all applicable current qualification and required checks pass. The founder's standing authorization of 2026-12-01 covers necessary ordinary and protected-path merges in the three repositories. Never bypass branch protection, waive a check or weaken a requirement. Record additional integration or founder-only acceptance still pending; do not check off a task until its named check passes.
- Keep holds local. Record the exact blocker evidence, owner, and observable release condition when a scope cannot land. Resolve the blocker or start another eligible root within capacity. Do not hold unrelated work behind D19, a founder-only step, stale base, or another task's failed gate. If qualification cannot run, preserve sources and receipts and concentrate on qualifying or draining existing changes. Do not flood CI with doomed retries. Retarget verified descendants after their parent lands; review and qualify actual relevant changes. Close only verified obsolete/superseded PRs with a traceable replacement or preserved source.
- Before dispatch, publication, merge, or retry, run the offline decision checker in [section 18](docs/plan/18-roadmap.md#check-the-next-delivery-decision) with actual inventory, dependencies, and evidence. Its result is not external qualification or merge authorization.
- Separate approval is still required for new policy decisions, changing security or acceptance requirements, branch-protection exceptions, dependency-policy waivers, purchases, credentials, live infrastructure, production deployment and public release, or other actions outside the standing mandate.

## 3. Model assignment and review (D18)

| Kind of work | Model and setting | Owns |
| --- | --- | --- |
| Design and visual work | Claude Opus 5.5 (`effort=xhigh`); Gemini 4 Neon (`thought_level=xhigh`) when Claude quota is exhausted | `web/`, admin console, and visual layout of docs, pricing, and security pages |
| Everything else | GPT-6.2 Sol (`reasoningEffort=xhigh`) | `services/`, `lib/`, Mesh migrations, Mesh gates, upstream Mesh fixes and additions, `bind-oss` (SDKs, CLI, spec, TypeScript/Swift runtimes), `infra/`, ClickHouse DDL and roles, `evals/`, benchmarks, runbooks, docs text, and email/Slack copy in `templates/` |

Rules:
- **Directory decides.** Section 21 tags every task; follow the directory boundary. `Opus` denotes the visual role, including its Neon fallback.
- **Visual work splits off.** A Mesh endpoint serving a page is Sol's PR; the page itself is Opus's PR.
- **Message text belongs to Sol.** Email, Slack, webhook payload copy and CLI text are Sol's work. Email and Slack templates live in `templates/`; CLI output lives in `bind-oss`. In-screen UI copy lives in the component with Opus.
- **Review follows the same split.** A fresh Opus subagent (or Neon during Claude quota exhaustion) reviews visual PRs; a fresh Sol subagent reviews all other PRs. The authoring subagent never reviews its own change. Each PR of a two-model task gets its own review. The automated, gitlink-only Mesh bump is exempt from model review (T0.1.8).
- **Claude quota fallback.** When Claude usage is exhausted, explicitly delegate visual implementation and fresh visual reviews to Gemini 4 Neon at `xhigh`. Do not wait for the quota reset or use Sol for visual work. Before replacing a quota-paused visual child, preserve its work and stop the original child to avoid duplicate work. When Claude quota is available again, use Opus for new visual assignments. Record the actual model and reason for the fallback. If Neon at `xhigh` is unavailable, report a local hold.
- **Restart after two failures.** Start a fresh subagent of the same model with the full brief and notes from both failures, subject to the Claude quota fallback above. Record the restart on the task; the coordinator tracks each model's failure rate.
- **Acid targets:** discover the configured provider instance IDs via `orchestrator_capabilities`. Delegate Sol to an enabled Codex instance, model `gpt-6.2-sol`, with `reasoningEffort=xhigh`; delegate Opus to an enabled `claudeAgent` instance, model `claude-opus-5-5`, with `effort=xhigh`; delegate the visual fallback to an enabled `antigravity` instance, model `gemini-4-neon`, with `thought_level=xhigh`. Pass the settings in `target.options` and verify the returned model and options.

## 4. Track ownership

Tracks are ownership boundaries, not serial queues. Multiple subagents work concurrently inside one track.

| Track | Phases | Owned paths in `bind` | Primary builder |
| --- | --- | --- | --- |
| `structuring` | P2, P3, P4, P9 (plus P1 ingest backend) | `services/loader/`, `services/gateway/`, `lib/registry/` (including resolution and slots), `lib/parser/`, `lib/parser_sql/`, `lib/matcher/`, `lib/miner/`, `lib/llm/`, `lib/redact/`, `lib/ingest/`, `lib/ingestquota/`, `lib/gatewaybatch/`, `lib/segment/`, `lib/objectstore/`, `lib/streamdiscovery/`, `lib/loadmeta/`, `lib/loadplan/`, `lib/loadrun/`, `lib/loadwrite/`, `lib/loadfinish/`, `lib/loadjanitor/`, `lib/github_app/`, `lib/indexing/`; GitHub App and drift API subpaths; `services/worker/` (indexing, structuring, drift, backfill, rollups, and worker core, excluding the other tracks' jobs) | Sol |
| `query-and-web` | P5, P6, P7, P8 (plus P1 common web shell and log viewer) | `lib/query/`, `web/` (excluding commercial subpaths), `services/api/` (chat, query, dashboards, alerts, log viewer, onboarding status, registry viewer and API core, excluding commercial and structuring subpaths), `services/worker/` (`dashboard`/`dashboards`, `alert`/`alerts`, `notification`/`notifications`/`notify`) | Sol (`lib/`, `services/`), Opus (`web/`) |
| `commercial` | P10 (plus P1 accounts) | `lib/oauth/`, `lib/session/`, `lib/magiclink/`, `lib/projects/`; commercial subpaths (`account`/`accounts`, `auth`, `session`/`sessions`, `oauth`, `magiclink`/`magic_link`, `billing`, `stripe`, `settings`, `admin`, `org`/`orgs`/`organization`/`organizations`, `team`/`teams`, `usage`, `retention`, `audit`, `token`/`tokens`/`api_token`/`api_tokens`, `pricing`, `checkout`, `project`/`projects`, `environment`/`environments`, `ingest_key`/`ingest_keys`) under `services/api/` and `web/`; account onboarding, deletion API and account web paths described below; `services/worker/` (`billing`, `stripe`, `usage`, `metering`, `retention`, `deletion`) | Sol (`lib/`, `services/`), Opus (`web/`) |
| `sdks` | P1, P3, P9 | `bind-oss` (separate public repo: `sdk-node/`, `sdk-swift/`, `cli/`, `spec/`, `runtime-ts/`, `examples/`) | Sol |
| `mesh` | Continuous | `vendor/mesh` (git submodule), `.gitmodules`, `docs/mesh-pin.md`, and upstream PRs to `mesh-lang` for every Mesh fix or addition | Sol |
| `infrastructure` | P0, P11 | `infra/`, `runbooks/`, `docs/runbooks/`, `monitoring/`, `lib/health/`, `services/health/` (health stub), `lib/otlp_retry/` (Bind's internal observability), `scripts/migrate`, `scripts/migrate.md`, `scripts/dev-services`, `scripts/smoke-storage` | Sol |
| `evaluation` | P0 onward | `evals/`, `benchmarks/`, `tests/`, `db/tests/`, CI gates and build scripts (`.github/workflows/`, `.github/actions/`, `scripts/ci/`, `scripts/check-track-ownership*`, `scripts/build-mesh`, `scripts/build-services`, `services/smoke-health`, `.gitleaks.toml`, `.gitleaksignore`, `deny.toml`) | Sol |
| `templates` | P1, P8 | `templates/` (email and Slack message templates) | Sol |

**Feature subpaths and existing filenames.** In the API, web and worker feature directories, the ownership checker matches the feature name or a filename/subdirectory stem beginning with that name followed by `_` or `-` (e.g. `auth_github.mpl`, `auth_email.mpl`, `auth_session.mpl`, `dashboard_run.mpl`). API wrappers such as `src/`, `routes/`, `handlers/` and `tests/` do not change ownership. Account `onboarding` and `deletion` API paths are commercial. Within API tests, `oauth/`, `mock_github.py`, `verify_auth.py`, `verify_github_browser.mjs` and `verify_project_deletion.py` are commercial; the GitHub App's `github/`, `github_app/` and `verify_github_connect`, `verify_github_repositories`, `verify_github_webhook` test stems, and `drift/`, are structuring. GitHub App integration is distinct from user OAuth sign-in.

**T1.8.1 web shell boundary.** All visual changes under `web/` belong to Opus, but not necessarily the same track. The account/auth/session clients and components, login/sign-in/sign-out, project/team account UI, `web/src/pages/{confirm,github-confirm,home,new}.*`, `web/src/shell/{project-switcher,team-switcher,sign-out-button}.*`, `web/src/lib/{last-project,return-to}.*`, `web/src/api/onboarding.*`, `web/src/onboarding/new-form.*` and sign-in/GitHub-sign-in/project-switcher E2E tests belong to commercial. The router, general API client, project layout/frame, navigation and context, common UI/styles, generic failure/notification screens, install UI and remaining web paths belong to query-and-web except for the feature carve-outs in the table. A T1.8.1 PR that edits both the account UI and the general shell requires the exact `shared` label, even though one visual model owns the whole PR. No task or model exemption overrides track ownership.

**New paths.** Unknown paths are not neutral. Extend the documented ownership map and checker with review when introducing a new package or repository path; `shared` alone cannot assign an owner.

### Ownership exceptions (neutral paths)

The following repo-wide paths do not belong to a single track and do not cause a cross-track conflict when edited alongside one track:
- `AGENTS.md`, `README.md`, `LICENSE*`, `.gitignore`, `.gitattributes`, `.editorconfig`, `Makefile`
- `docs/gates/**` (every gate writes its own report to `docs/gates/<name>.md`)
- `docs/plan.md`, `docs/plan/**`, `.audit/**`, and general `docs/**` outside `docs/runbooks/**` (`infrastructure`) and `docs/mesh-pin.md` (`mesh`)
- Bootstrap placeholders `lib/.gitkeep`, `services/.gitkeep` and general `services/README.md`

## 5. Shared-file rule and timestamped migrations

Only three shared areas exist in `bind`:
1. **`lib/record/`** (`RawRecord` definition)
2. **Postgres migrations directory** (`migrations/`, `migrations/postgres/`, `db/migrations/`, `db/migrations/postgres/`, `db/postgres/migrations/`, `schema/postgres/`)
3. **ClickHouse DDL directory** (`migrations/clickhouse/`, `db/migrations/clickhouse/`, `db/clickhouse/migrations/`, `ddl/`, `ddl/clickhouse/`, `clickhouse/ddl/`, `clickhouse/migrations/`, `schema/clickhouse/`)

Rules:
- **Timestamped migration exception.** Every new Postgres migration and ClickHouse DDL change MUST be its own newly added file with a valid UTC timestamp prefix in its name (canonical format: `YYYYMMDDHHMMSS_<slug>.up.sql` and its matching `.down.sql` for reversible SQL migrations, as in `db/migrations/postgres/`; standalone `.sql` or `.mpl` timestamped files are also recognized, e.g. `20261126143000_create_events.sql`). Adding a new timestamped migration or DDL file does **not** itself require the `shared` label and may run in parallel with other tasks. Both new files in an up/down pair qualify independently. A move from outside a schema directory also creates a new destination; ordinary ownership applies to the source. Moving an existing schema file still requires the lock. Other shared-lock and cross-track rules still apply.
- **When the `shared` label is required.** A pull request MUST carry the exact, case- and whitespace-sensitive `shared` label if it:
  - edits files belonging to **two or more tracks** (including renames across tracks),
  - touches **`lib/record/`** (`RawRecord`), or
  - **modifies, renames, or deletes** an existing file in a schema directory, or adds a **non-timestamped** file (e.g. `schema.sql`, `001_init.sql`, runner scripts) to a schema directory.
- **Serialization.** The coordinator serializes two `shared` tasks only when both change the same table definition or both change `RawRecord`.

### CI enforcement

[`.github/workflows/track-ownership.yml`](.github/workflows/track-ownership.yml) runs [`scripts/check-track-ownership.mjs`](scripts/check-track-ownership.mjs) on pull requests (`opened`, `synchronize`, `reopened`, `labeled`, `unlabeled`, `ready_for_review`). Adding or removing the `shared` label automatically reruns the check. The gate also rejects additions or modifications of stale `native/` paths and Envoy implementation/configuration paths (section 6), even with `shared`. It permits removal of those paths and legitimate documentation; review also checks for forbidden implementations embedded in generically named files.

**Protected governance and CI changes.** Changes to `AGENTS.md`, CI workflows/actions, `scripts/ci/` or the ownership checker and its self-tests require a fresh independent Sol review and founder authorization before merge. The standing in-plan merge authority in section 2 satisfies the founder authorization for necessary changes that preserve controls; any relaxation of ownership, security or acceptance requirements or exception to the gate needs specific founder approval. The gate runs the candidate's own code, so its passing status is not evidence that it has not weakened its rules. Protected-path review and authorization must be enforced outside the candidate-controlled workflow, through repository rules or merge approval; the `shared` label and self-tests do not substitute for those controls. The gitlink-only automated Mesh bump exemption is unchanged.

Run locally before pushing:

```bash
node scripts/check-track-ownership.mjs --base main --head HEAD
# Simulate with the shared label:
node scripts/check-track-ownership.mjs --base main --head HEAD --labels shared
# Run self-tests:
node --test scripts/check-track-ownership.test.mjs
```

## 6. Mesh dogfooding and newest pin (D2b, D19, D21)

Mesh is the backend language. When a language, compiler, runtime, standard library or package capability is missing or broken, add or fix it in Mesh itself, not in Bind.

- **No Bind-native packages or front proxy.** No `native/` directory, Rust kernel, Envoy or other front proxy in Bind. gzip/zstd, protobuf, tar, RS256, tree-sitter and HTTP server improvements belong upstream in `mesh-lang` (M21–M32); an upstream Mesh module may wrap existing C or Rust libraries. Cloudflare connects directly to `gateway` and `api`, with TLS terminating in Mesh. Profile and speed up Mesh if the loader misses its throughput target; run on more cores or add gateway nodes as specified in section 18 rather than move the work out of Mesh.
- **Reproduce first.** The agent that discovers a Mesh defect fixes it as part of the task. Write a minimal reproduction in `vendor/mesh`, then the fix with its Mesh test and laws where the fix touches pure code. Upstream additions also ship with tests, and any C/Rust wrappers get upstream fuzz targets (section 17); Bind keeps integration tests calling the upstream additions.
- **Fix upstream.** Open a PR to `mesh-lang`; the coordinator merges it under section 2’s standing authority after independent review and qualification. Until it merges, the feature branch may point `vendor/mesh` at the fix commit rebased on the newest upstream `main`. The next successful hourly bump returns it to `main`.
- **Temporary workarounds only for oversized fixes.** If the fix is too large for the task, start a separate Mesh track task immediately, record the gap in section 18, and remove the workaround when its fix lands. Improvements do not block a phase, but are still fixed in Mesh.
- **Stay current.** `vendor/mesh` follows the newest upstream `main` (with `branch = main` in `.gitmodules`). Build the toolchain from the exact recorded commit for reproducibility. Each hour the bump job checks upstream and opens a gitlink-only PR when it advances; automatically merge it only when the toolchain builds and the full suite, including law checks, passes (T0.1.8). If a bump fails, leave Bind on the last passing commit, make the failure the top Mesh track task, and fix forward in Mesh or Bind, whichever is wrong. Do not hold the pin back to avoid a fix or block unrelated tasks while it is tested.

## 7. Durable background work (D22)

All background queues in `worker` (repo sync, indexing, structuring, backfills, dashboards, alerts, notifications, metering, rollups and retention) use Mesh's Postgres-backed durable `Jobs`. Do not build a separate queue table, notification outbox or homegrown runner. Use `notify.send` jobs for notification delivery.

Use the built-in transactional enqueue (`Jobs.enqueue_in`), uniqueness, request and effect keys, per-job `timeout_ms`, `retry_after` and `snooze`, cron, post-commit wake-ups, queue control and runner events as appropriate. Run untrusted tar unpacking and tree-sitter parsing in separate OS-process job attempts. The P0 Jobs soak (T0.3.7) must verify the features Bind relies on; fix any gaps in Mesh. The loader is an ordered sequencer with one owner per shard, not a job queue.

## 8. Laws and tests (D20)

- Every pure Mesh decision function gets a law or proof in the same PR, and a `meshc test` regression test of the compiled function. The section 17 loading invariants fit into named theorems where possible; the simulator covers the rest. Keep unit, integration and end-to-end behavior tests; laws do not replace tests of effects, actors, I/O or native calls.
- Use `[verify] law_roots = ["laws"]` in each Mesh package's `mesh.toml`. CI runs `meshc verify . --json` and `--preserve` against a baseline built from the base branch by the trusted compiler outside the candidate checkout. A deleted law or a failed verification blocks the merge; a deliberate changed requirement needs the exact `law-change` label and explicit review approval of the change (section 17). Nightly, run `meshc verify . --verdict --emit-proof` and replay the artifacts with `meshc replay --project`.
- For a new law the checker genuinely reports as unsupported, keep it in `laws-pending/` outside the verification root, keep its regression test running, and open a Mesh track task under M17 to support it. Move it into `laws/` once supported. Do not change the function merely to satisfy the checker. A previously passing law that regresses, checker crash, disagreement or other checker defect is a Mesh fix, not a reason to hide an active law in `laws-pending/`.
- Checks run against the recorded Mesh commit, updated by D19. Use section 17's test/eval/gate schedule and real artifacts for task evidence.
