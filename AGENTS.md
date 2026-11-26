# Bind Agent Guide

Operating rules for agents working in the `bind` repository. Every rule here derives from [docs/plan/18-roadmap.md](docs/plan/18-roadmap.md), [docs/plan/21-task-breakdown.md](docs/plan/21-task-breakdown.md), and [docs/plan/03-tech-stack.md](docs/plan/03-tech-stack.md).

## 1. How to run a task

1. **One task, one pull request.** Take a single task from `docs/plan/21-task-breakdown.md` unless it explicitly splits across models or fans out. Sizes are `S` (one small change), `M` (feature with tests), and `L` (linked changes in one reviewable unit); split anything larger.
2. **Read only the sections your task needs.** Read the plan section named in the epic heading before writing code (and `docs/plan/02-architecture.md`, `05`, `06`, or `07` when touching core shapes). Do not load the entire plan into one brief.
3. **Stay inside your track's directories.** Do not edit another track's files without coordinating via the `shared` label (section 4).
4. **Done rule.** A task is done only when its check has run against the real artifact and the pull request links the evidence: a test run, a log line, a screenshot, or a report file (`docs/gates/<name>.md`). A passing compile is not a check.

## 2. Parallel execution: start every unblocked task at once

The coordinator maximizes width and never queues work that can start:

1. **Start every task whose inputs exist, at once.** Phases and epics are dependency sets, not gates. Never wait for a phase, epic, or neighbor to finish before starting an unblocked task.
2. **One subagent, one task, one worktree.** Every subagent runs in its own isolated worktree and branch. Subagents never share a checkout.
3. **Fan out explicitly parallel tasks.** Tasks marked "one task per kind", "per primitive", or "per tool" spawn one subagent each (e.g., 10 query kinds, 18 primitives, 10 chat tools in parallel).
4. **Split two-model tasks at the directory boundary.** A task tagged with two models runs as two parallel subagents and two pull requests against the fixed plan contract. The first model named owns the task's check.
5. **Build against contracts before the other side exists.** Sections 5, 6, and 7 fix the data shapes. Web tasks start against API stubs; SDK tasks start against a fake gateway.
6. **Verify in parallel.** Checks, reviews, and verification lanes run as soon as a task finishes while its author starts the next unblocked task.
7. **Replace stalled subagents.** If a subagent makes no observable progress for its task size, stop it and launch a replacement with the full brief.
8. **Never block on founder-only or wall-clock steps.** Request founder steps on day one and start wall-clock measurements as early as inputs allow, without holding unrelated work.

## 3. Model assignment and review

| Kind of work | Model and setting | Owns |
| --- | --- | --- |
| Mesh | GPT-6.2 Sol (`reasoningEffort=xhigh`) | `services/`, `lib/`, `native/`, Mesh migrations, Mesh gates, and fixes in `vendor/mesh` |
| User-facing UI | Claude Opus 5.5 (`effort=xhigh`). Gemini 4 Neon (`gemini-4-neon-xhigh`) while Opus usage is exhausted. | `web/`, admin console, and visual layout of docs, pricing, and security pages |
| Everything else | Gemini 4 Neon (`xhigh`) | `bind-oss` (SDKs, CLI, spec, TS/Swift runtimes), `infra/`, ClickHouse DDL and roles, `evals/`, benchmarks, runbooks, docs text, and email/Slack copy in `templates/` |

Rules:
- **Directory decides.** Section 21 tags every task; follow the directory boundary.
- **Opus usage fallback.** Send new visual tasks and unfinished visual tasks blocked by the usage limit to Gemini 4 Neon at `xhigh`. Preserve the work, record the handoff, and keep one active writer per task. Route new visual tasks back to Opus when usage returns.
- **Mesh wins a tie.** A Mesh endpoint serving a page is Sol's PR. The page follows the visual work assignment.
- **Message text belongs to Gemini.** Gemini writes email, Slack, webhook payload copy, and CLI text in `templates/` or `bind-oss`. Sol writes the Mesh code that renders and sends them. In-screen UI copy follows the visual work assignment.
- **Cross-family review.** A PR is reviewed by the two families that did not write it. Start Sol review for Neon-authored visual changes while Opus usage is exhausted, and queue the Opus review.
- **Handoff on repeat failure.** A model that fails a task twice hands it off to the next family in the order `Sol -> Opus -> Gemini`, recorded on the task. Keep Gemini briefs scoped to only the plan sections required.

## 4. Track ownership

Tracks are ownership boundaries, not serial queues. Multiple subagents work concurrently inside one track.

| Track | Phases | Owned paths in `bind` | Primary builder |
| --- | --- | --- | --- |
| `structuring` | P2, P3, P4, P9 (plus P1 ingest backend) | `services/loader/`, `services/gateway/`, `lib/registry/`, `lib/llm/`, `lib/redact/`, `native/` (`mesh-treesitter`, `mesh-codec`, `mesh-rs256`, `mesh-archive`, `mesh-logkernel`), `services/worker/` (indexing, structuring, drift, backfill, rollups, and worker core) | Sol |
| `query-and-web` | P5, P6, P7, P8 | `lib/query/`, `web/` (excluding commercial subpaths), `services/api/` (chat, query, dashboards, alerts, and api core), `services/worker/` (`dashboard`/`dashboards`, `alert`/`alerts`, `notifications`/`notify`) | Sol (`lib/`, `services/`), Opus (`web/`) |
| `commercial` | P10 (plus P1 accounts) | Commercial subpaths (`accounts`, `auth`, `sessions`, `billing`, `stripe`, `settings`, `admin`, `orgs`/`organizations`, `teams`, `usage`, `retention`, `audit`, `tokens`/`api_tokens`, `pricing`, `checkout`) under `services/api/`, `web/`, and `services/worker/` (`billing`, `stripe`, `usage`, `metering`, `retention`, `deletion`) | Sol (`services/`), Opus (`web/`) |
| `sdks` | P1, P3, P9 | `bind-oss` (separate public repo: `sdk-node/`, `sdk-swift/`, `cli/`, `spec/`, `runtime-ts/`, `examples/`) | Gemini |
| `mesh` | Continuous | `vendor/mesh` (git submodule), `docs/mesh-pin.md`, and upstream PRs to `mesh-lang` | Sol |
| `infrastructure` | P0, P11 | `infra/`, `runbooks/`, `docs/runbooks/`, `monitoring/` | Gemini |
| `evaluation` | P2 onward | `evals/`, `benchmarks/`, CI gates (`.github/workflows/`, `.github/actions/`, `scripts/ci/`, `scripts/check-track-ownership*`) | Gemini |
| `templates` | P1, P8 | `templates/` (email and Slack message templates) | Gemini |

### Ownership exceptions (neutral paths)

The following repo-wide paths do not belong to a single track and do not cause a cross-track conflict when edited alongside one track:
- `AGENTS.md`, `README.md`, `LICENSE*`, `.gitignore`, `.gitattributes`, `.editorconfig`, `Makefile`
- `docs/gates/**` (every gate writes its own report to `docs/gates/<name>.md`)
- `docs/plan.md`, `docs/plan/**`, `.audit/**`, and general `docs/**` outside `docs/runbooks/**` (`infrastructure`) and `docs/mesh-pin.md` (`mesh`)

## 5. Shared-file rule and timestamped migrations

Only three shared areas exist in `bind`:
1. **`lib/record/`** (`RawRecord` definition)
2. **Postgres migrations directory** (`migrations/`, `migrations/postgres/`, `db/migrations/`, `db/migrations/postgres/`, `db/postgres/migrations/`, `schema/postgres/`)
3. **ClickHouse DDL directory** (`migrations/clickhouse/`, `db/migrations/clickhouse/`, `db/clickhouse/migrations/`, `ddl/`, `ddl/clickhouse/`, `clickhouse/ddl/`, `clickhouse/migrations/`, `schema/clickhouse/`)

Rules:
- **Timestamped migration exception.** Every new Postgres migration and ClickHouse DDL change MUST be its own newly added file with a valid UTC timestamp prefix in its name (canonical format: `YYYYMMDDHHMMSS_<slug>.sql` or `.mpl`, e.g. `20261126143000_create_events.sql`). Adding a new timestamped migration or DDL file does **not** require the `shared` label and may run in parallel with other tasks.
- **When the `shared` label is required.** A pull request MUST carry the exact `shared` label if it:
  - edits files belonging to **two or more tracks** (including renames across tracks),
  - touches **`lib/record/`** (`RawRecord`), or
  - **modifies, renames, or deletes** an existing file in a schema directory, or adds a **non-timestamped** file (e.g. `schema.sql`, `001_init.sql`, runner scripts) to a schema directory.
- **Serialization.** The coordinator serializes two `shared` tasks only when both change the same table definition or both change `RawRecord`.

### CI enforcement

[`.github/workflows/track-ownership.yml`](.github/workflows/track-ownership.yml) runs [`scripts/check-track-ownership.mjs`](scripts/check-track-ownership.mjs) on pull requests (`opened`, `synchronize`, `reopened`, `labeled`, `unlabeled`, `ready_for_review`). Adding or removing the `shared` label automatically reruns the check.

Run locally before pushing:

```bash
node scripts/check-track-ownership.mjs --base main --head HEAD
# Simulate with the shared label:
node scripts/check-track-ownership.mjs --base main --head HEAD --labels shared
# Run self-tests:
node --test scripts/check-track-ownership.test.mjs
```

## 6. Mesh fix procedure

The backend language is Mesh (decision D2b); switching backend languages is out of scope. When an agent hits a Mesh compiler, stdlib, or runtime defect:

1. **Reproduce first.** Write a minimal reproduction inside `vendor/mesh`.
2. **Fix upstream.** Open a pull request against `mesh-lang`. The founder merges upstream PRs as maintainer.
3. **Move the pin separately.** Once merged upstream, open a separate PR in `bind` that updates only `vendor/mesh` (and `docs/mesh-pin.md`) and runs the full test suite. Other tasks continue on the existing pin meanwhile.
4. **Ship workarounds when faster.** If a Mesh fix takes longer than the documented workaround in `docs/plan/18-roadmap.md` (items M1–M16), file the defect and ship the workaround. Never block a phase on an item marked `Improvement`.
