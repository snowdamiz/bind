# Durable dashboard runs

The [DashboardRuns package](../../services/worker/dashboard/runs/dashboard_runs.mpl) stores one active run per project. `DashboardRunRef` holds the organization ID, project ID, and a caller-generated UUID. An admission retry reuses the UUID and the original trigger inputs. It returns `replay` if the database already admitted that request.

## Admission and policy

`admit_dashboard_run` takes the worker pool, run reference, and a typed trigger. Times are epoch nanoseconds. The worker supplies observations from the authorized project.

| Mesh trigger | Caller inputs | Database admission |
| --- | --- | --- |
| `FirstStructuredEvents` | First event time, count of event types with published parsers, total event count | Once per project after three published event types and 200 total events, or 10 minutes after the first event |
| `SchemaChange` | `FirstActiveParser` or `KnownSemantic`, first and last change times in the burst, qualifying event count | At least 100 events and 30 minutes of quiet or six hours from the first change. The next burst starts after the last admitted change. |
| `RegistryBreak` | Last break time and live item IDs that use the broken references | Five minutes of quiet, with distinct item IDs checked against the live revision |
| `WeeklyReview` or `WeeklyReviewWithoutViews` | Last view time or an explicit absence of views | One staggered UTC weekly slot, or a calendar-month slot after 14 days without a view |
| `UserRequest` | Authenticated user UUID | The user must be a project editor. |

Postgres admits up to four automatic runs per rolling 24 hours and six manual runs per rolling hour. It counts admissions, including runs that later fail. Admission records the policy and publication rechecks it before effects. `set_dashboard_autoplay` uses the API pool and takes the organization ID, project ID, authenticated owner or admin UUID, and mode. The default is `Automatic`. `SuggestOnly` and manual requests yield suggestions. `Off` denies automatic admission and stops active automatic work on its next authority check. A policy change after admission prevents automatic apply even if the setting returns to `Automatic`.

The browser can submit a manual request with its session and a stable request
UUID. The receipt tracks admission, worker handoff, and the published offer
count. [Browser wire and gate](dashboard-user-request.md)

## Project settings

Open **Settings** in the project to read or change dashboard agent autonomy. The project API reads and updates `/v1/projects/:project_id/settings/dashboard-autonomy`. The GET response includes the mode, a decimal-string `version`, and `can_edit`. Owners and admins can POST a mode and the read `expected_version` with their current CSRF token. A stale version returns `409`. Saving the current mode leaves the version and audit log unchanged. Every actual change advances the policy version and appends `dashboard.autonomy.update` in the same transaction.

The API gate verified owner and admin writes, member and viewer refusals, tenant and CSRF checks, two competing updates, and the audit trail. A prepared automatic run switched to suggestions after a policy change and stayed fenced when the mode returned to `automatic`. `off` blocked automatic work and permitted a manual request. Chromium and WebKit saved the setting through the built app, reloaded it, and verified the viewer's read-only view. Both gates used pinned Mesh and disposable PostgreSQL 17.11. [Browser fixture](../../web/fixture/dashboard-autonomy.live.spec.ts)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/settings/tests/verify_autonomy.py --browser
```

## Attempts and checkpoints

`claim_dashboard_run` issues a two-minute lease. Its receipt includes the fixed cutoff, base revision, deletion epoch, record exclusions, captured autoplay and policy epoch, trigger evidence, and committed stages. `next_dashboard_stage` identifies the first uncommitted stage. `checkpoint_dashboard_stage` rejects out-of-order or differing replay payloads. `renew_dashboard_attempt` extends a live lease. `release_dashboard_attempt` allows immediate handoff, and `abandon_dashboard_run` ends terminal work. An expired lease can be reclaimed with a fresh token. Active runs expire 24 hours after admission.

The stage order is profile, trigger, load, propose, score, arrange, execute, fill, and publish. The profile checkpoint also writes the trigger receipt from admission. Load stores `inputs_hash` as a lowercase SHA-256 digest. Propose and score store `candidates` and `scores` arrays. Arrange stores a closed, redacted `model_output` object or JSON null for fallback. Execute and fill store `dropped` arrays whose entries include a `reason`. Publish stores the returned revision and `applied_patches`, which is empty for suggestions and no-ops. Postgres caps supplied stage objects at 64 KiB each and the trigger signal at 16 KiB. `inspect_dashboard_run` returns the evidence while the run's deletion epoch is current.

## Publication transaction

`lock_dashboard_publication` runs inside the caller's short READ COMMITTED transaction. It holds the policy, deletion, and live revision authority through the transaction and returns `Apply(budget)`, `Suggest`, or `Blocked(status)`. The apply budget carries the Section 8 operation caps or the specific item IDs for registry repair. An existing dashboard on a first-events trigger receives suggestions.

The application uses the existing `dashboard_publish_revision` authority for a validated revision. The changelog actor is `agent` with `dashboard_run_actor_id(attempt.run)`. The transaction calls `finish_dashboard_run` with the published revision or `None` for suggestions or no-op. A finish error rolls back the transaction. The database checks the canonical run actor and prevents reuse across revisions.

Production signal readers, Jobs enqueue and recovery wiring, planner execution and health checks, patch budget enforcement, and publication and suggestion acceptance callers belong to integration. The run store records committed checkpoints. An interrupted external request can require a retry before its checkpoint commits.

## Native gate

Run the fixture with a compiler built at the Bind Mesh pin and PostgreSQL 17 on the host.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR="$(pg_config --bindir)" python3 services/worker/dashboard/runs/tests/verify.py
```

The fixture starts a disposable PostgreSQL cluster and exercises the compiled Mesh entry points using the runtime database roles. It checks migration replay and down/up, scope and deletion, trigger timing and quotas, lease handoff, checkpoint replay, revision and policy races, and publication rollback. The fixture uses synthetic stage outputs and calls the actual revision authority.

The native fixture and the existing revision publication fixture passed on PostgreSQL 17.11 with Mesh at the Bind pin `61f423a8`.
