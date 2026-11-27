# T6.7 dashboard run Jobs

The trusted worker runs `dashboard.run` v1 in the `bind-dashboard-runs`
namespace. Each attempt starts in a fresh process. Three jobs advance a run
through `ThroughArrange`, `ThroughFill`, and `ThroughPublication`. Jobs
payloads carry the organization, project, admitted run UUID, and boundary.
The worker reloads the operator placement and checks the scoped run before it
opens the coordinator. A later boundary requires its predecessor's checkpoint.
[Jobs implementation](../../services/worker/dashboard/jobs/dashboard_run_jobs.mpl)

First-events admission uses the settled loader and published parser reader.
`admit_first_dashboard_job` commits admission and the arrange job together.
The trusted service polls settled metadata for its assigned projects. The
poller can wake a project when a candidate's ten-minute deadline passes without
another loader write. The automatic source uses a fixed run UUID per project.
[First structured events](dashboard-first-events.md)

For other trusted signal sources, the producer calls
`enqueue_admitted_dashboard_job` in the admission transaction after Postgres
returns `admitted` or `replay`. Propagate an enqueue error to roll back the
transaction. Retry an ambiguous admission with the original run UUID and
signal data. [Run admission](dashboard-runs.md) · [Coordinator](dashboard-coordinator.md)

Browser `user_request` admission commits independently. The same trusted
poller resumes its Arrange handoff from the authorized run row and records
the Jobs UUID in the enqueue transaction. [Browser wire and gate](dashboard-user-request.md)

Each intermediate job enqueues its successor after the coordinator commits the
boundary and releases the run lease. The runner settles the predecessor after
the enqueue succeeds. Repeating the handoff uses the same request key, even if
the original enqueue committed before the worker died. The coordinator keeps
the original cutoff and meter key, and publishes the revision and run receipt
in one transaction. Busy or fenced leases retry. A job that exhausts retries
can be redriven by its existing Jobs ID while the run is still active. The
database expires runs after 24 hours.
[Mesh Jobs gate](jobs.md) · [Dashboard publication](dashboard-publication.md)

## Production prerequisites

1. Apply the Bind PostgreSQL and ClickHouse migrations, including first-events
   wake, browser run requests, planner policy, and field-statistics authority. Install the pinned
   Mesh Jobs schema in the same PostgreSQL application database. Grant Jobs
   producer and worker access to the scoped `bind_worker` login.
2. Deliver the following files in the trusted worker's `CREDENTIALS_DIRECTORY`.
   Give each ClickHouse login its named role as its only default role. Use the
   grants, row policies, and settings profiles from the ClickHouse migrations.

   | Credential file | Value |
   | --- | --- |
   | `dashboard_runs_database_url` | Application database URL for `bind_worker` |
   | `clickhouse_dash_password` | Password for `bind_dash` with `bind_dash_role` |
   | `clickhouse_dash_long_password` | Password for `bind_dash_long` with `bind_dash_long_range_role` |
   | `clickhouse_field_stats_password` | Password for `bind_field_stats` with `bind_field_stats_role` |

3. Set `BIND_DASHBOARD_RUNS_CLICKHOUSE_URL` to the assigned cluster's bare
   HTTPS origin or its loopback HTTP proxy. For an internal CA, use the Envoy
   listener that verifies the upstream certificate and identity.
   [ClickHouse transport gate](logs-staging-transport.md)
4. Set `BIND_DASHBOARD_RUNS_PLANNER_MODE=disabled` for deterministic planning.
   For `enabled`, provision the approved endpoints, spend controls, and
   managed OpenRouter credential. The worker checks each project's current
   processing setting. Disabled or opted-out runs use the deterministic layout.
   [Planner policy](dashboard-planner-policy.md)
5. Set `BIND_DASHBOARD_RUNS_PROJECTS_FILE` to the operator-managed JSON array
   of assignments. Include each project once with a positive UInt32
   `project_id` and a lowercase UUID `org_id`. The file limit is 65,535
   bytes. Use the same assignments on replicas sharing the queue and replace
   the file atomically. Restart the placement's workers together when changing
   the database or ClickHouse configuration.

Startup checks the configured database role and the three ClickHouse identities
before starting Jobs. Admission and transactional enqueue share the runner's
application pool. Each attempt opens its own pool on that same database and
uses it for the coordinator. The coordinator reads a saved app profile as of
the admitted cutoff when the project has exactly one linked repository. Zero
or multiple linked repositories yield no profile. A trusted worker with the
placement variable unset serves health with dashboard runs disabled. The
sandbox worker serves health without starting Jobs.
[Authority loader](../../services/worker/dashboard/jobs/dashboard_run_authority.mpl)

## Remaining signal sources

First-events wake is wired to the loader and registry. Schema-change producers
still need to send publication changes and event counts. Registry-break producers
need the affected dashboard item IDs. A weekly review scheduler needs dashboard
view recency. Chat actions still need to submit the authorized requesting
actor. Each source must retain the same run UUID for retries. The observation
reader still needs actor history and first-event reach, the 14-day release
population, dashboard usage aggregates, and per-item retirement evidence.
[Coordinator observations](dashboard-coordinator.md)

## Run the local gate

Use the pinned Mesh compiler and runtime, Docker with the cached PostgreSQL and
ClickHouse images, Python, and `psql`. Set `BIND_MESH_SOURCE` if the pinned
source tree is outside `vendor/mesh`. The gate uses its Jobs role-grants fixture.

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B services/worker/dashboard/jobs/tests/verify.py
```

The gate runs the native worker in sandbox, unconfigured trusted, and
configured trusted modes. It also builds the worker with a fixture authority
and a loopback provider to verify rollback on an arrange enqueue
commit failure, repeated admission, process loss before and after a successor
enqueue, stable Jobs IDs, and a single provider call and revision. It checks
retry after an expired dashboard run lease, the admitted cutoff, and tenant
boundaries in ClickHouse. In suggest-only mode, the run leaves the head empty
until the user accepts.
[Gate fixture](../../services/worker/dashboard/jobs/tests/verify.py)

Passed on macOS arm64 with Mesh `61f423a8`, PostgreSQL 18.7, and ClickHouse
26.3.72.6. The production worker used managed credentials, the deployed roles,
and Storage v1 parser bindings. Settled loader units woke two projects.
The automatic run published one revision and preserved it on restart. The
suggest-only run kept the head empty until the owner accepted its layout.
Both runs stored cutoff-bound observation and field-statistics receipts.
The explicit disabled case and the enabled deployment with a project opt-out
each recorded zero provider connections and zero meter rows. Startup rejected
missing configuration, a URL with a query string, an elevated PostgreSQL
login, and a ClickHouse login without its required role.

The fault-injection cases use distinct projects for the volume and timer paths.
The volume case starts with 199 settled rows and a prepared 200th row.
Two workers contend for admission after the final settlement. The timer case
crosses ten minutes with the loader receipt unchanged, even though an older
mixed-project unit contains events only for a different project. Each case
finishes one run with one arrange, fill, and publication job.

The gate also checks raw-only traffic, autoplay off, a wrong organization, and
a project outside the placement. A failed enqueue in another project rolls
back its admission while the volume and timer projects proceed. Restart recovers
the failed admission and preserves both completed runs and their Jobs IDs.
[Automatic fixture cases](../../services/worker/dashboard/jobs/tests/verify.py)

The native field-statistics and email worker gates also passed when the Jobs
service was introduced. The app-profile gate passed with the complete worker
tree and pinned Mesh role fixture staged for its local build.
