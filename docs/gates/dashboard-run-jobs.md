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

For other signals, the trusted producer calls
`enqueue_admitted_dashboard_job` in the admission transaction after Postgres
returns `admitted` or `replay`. Propagate an enqueue error to roll back the
transaction. Retry an ambiguous admission with the original run UUID and
signal data. [Run admission](dashboard-runs.md) · [Coordinator](dashboard-coordinator.md)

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

Leave `BIND_DASHBOARD_RUNS_PROJECTS_FILE` unset until the production authority
is connected. A trusted worker with the variable set exits with an explicit
startup error. The normal worker starts with dashboards disabled when the
variable is unset. The sandbox worker serves health without starting Jobs.

The authority loader needs the following inputs.

- An operator-managed JSON array of `project_id` and `org_id` assignments for
  the worker's placement. Use the same assignments at admission and execution.
- The scoped `bind_worker` connection to the application database with the
  pinned Mesh Jobs schema installed and available to that role. Admission and
  transactional enqueue use the same database.
- The placement's short- and long-range dashboard query readers, field-statistics
  reader, and project repository selection for the saved app profile.
- A production observation reader that supplies authorized archetype inputs,
  volume, usage, retirement evidence, and scope choices at the run's cutoff.
  It must respect the registry and deletion authority on the load basis.
- Current per-project model-processing policy, approved model endpoints, spend
  limits, and the corresponding provider credential where model use is enabled.

The authority loader currently returns an error because the production
cutoff-bound observation reader and per-project planner policy are missing. Connect
published schema changes with event counts, registry breaks with affected item
IDs, and scheduled reviews with dashboard view recency to the observed-signal
adapter. The product's authenticated user and chat actions also need a call
to the adapter with the authorized requesting actor. Each source must retain
the same run UUID for retries.
[Authority loader](../../services/worker/dashboard/jobs/dashboard_run_authority.mpl)

## Run the local gate

Use the pinned Mesh compiler and runtime, Docker with the cached PostgreSQL and
ClickHouse images, Python, and `psql`. Set `BIND_MESH_SOURCE` if the pinned
source tree is outside `vendor/mesh`. The gate uses its Jobs role-grants fixture.

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B services/worker/dashboard/jobs/tests/verify.py
```

The gate builds and runs the native worker in sandbox, unconfigured trusted,
and requested dashboard modes. It then builds the same worker with a fixture
authority and a loopback provider. It verifies rollback on an arrange enqueue
commit failure, repeated admission, process loss before and after a successor
enqueue, stable Jobs IDs, and a single provider call and revision. It checks
retry after an expired dashboard run lease, the admitted cutoff, and tenant
boundaries in ClickHouse. In suggest-only mode, the run leaves the head empty
until the user accepts.
[Gate fixture](../../services/worker/dashboard/jobs/tests/verify.py)

Passed on macOS arm64 with Mesh `61f423a8`, PostgreSQL 18.7, and ClickHouse
26.3.72.6. The automatic cases use distinct projects for the volume and timer
paths. The volume case starts with 199 settled rows and a prepared 200th row.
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
