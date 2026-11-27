# T6.7 dashboard run coordinator

Use `admit_dashboard_signal` with `FirstEvents` to derive first-run signals
from settled loader records and published parsers. For schema changes,
registry breaks, weekly reviews, and user requests, pass the authorized
`DashboardTrigger` to `Observed`. Postgres owns debounce, deduplication,
budgets, and admission. Reuse the run UUID on retry.
[Coordinator package](../../services/worker/dashboard/coordinator/dashboard_coordinator.mpl)

Call `coordinate_dashboard_run` with `ThroughArrange`, `ThroughFill`, or
`ThroughPublication` for the three Jobs boundaries. Each invocation claims
and renews the run lease, restores its committed receipts, and releases the
lease at intermediate boundaries. A finished run returns its publication
receipt on replay. A retryable failure releases the lease and a permanent
failure abandons the run. The claim's cutoff, base, deletion epoch, and
exclusions govern the work. A registry epoch recorded at load also fences
publication inside the same transaction as suggestions, revision, and finish.
[Run authority](dashboard-runs.md) · [Publication](dashboard-publication.md)

The caller supplies a scoped query executor, the relevant repository if known,
a field-statistics reader for inline first-run refresh, and the current model
policy, endpoints, and spend limits. Set `DashboardCoordinator.observe` to
`dashboard_observation_reader(pool, reader_for)` from
`DashboardObservationReader`. Pass the application `bind_worker` pool and a
resolver that accepts a `DashboardRunRef` and returns the assigned cluster's
`ClickHouseLogReader` under `bind_dash_role`. Supply the separate
`bind_field_stats_role` reader through `statistics_reader`. The caller owns
placement, credentials, signal sources, and scheduling.
[Reader source](../../services/worker/dashboard/coordinator/dashboard_observation_reader.mpl)

The reader captures the active published registry and verified Storage v1
bindings under a scoped PostgreSQL snapshot. Fields need a live active parser
binding. Grouping is limited to supported field types classified as `none` for
PII. Actor and account coverage count only rows with the exact approved role
binding for their parser era. Recorded publication times after the cutoff
exclude those parsers from the active inventory. Legacy memberships with
qualified storage and no publication time use the captured current registry.

ClickHouse scans the seven-day event-time window ending at the exclusive run
cutoff. The logs scan supplies project volume, freshness, error count, and up
to 32 distinct values per scope dimension after syntax and redaction checks.
The reader omits a scope dimension if more than 32 values match its syntax
filter. The structured scan supplies event volume, freshness, and role
coverage under the correction visibility predicate. Mixed and unspecified
severity leave the event severity unset.
Both scans apply the claimed deletion exclusions. The reader verifies the
registry and deletion epochs, exclusion set, base revision, and field-statistics
source revision around the scans. The existing load stage attaches exact-cutoff
cached field stats when their volume and freshness agree with the observation.

Actor histories and first-event reach, a qualified 14-day release population,
usage aggregates, and per-item retirement evidence are unavailable through
this reader. The coordinator still loads authoritative dashboard suppressions.
Counts describe visible rows in the assigned stores, including late arrivals
whose event times precede the cutoff.

Propose and score receipts bind the inputs and ranked candidates used by
arrange. Stage receipts use the existing 64 KiB limit. Arrange records one
closed reply or null for deterministic layout. Existing pages, sections, and
items use model-local references that resolve through the captured base.
A committed arrange receipt prevents a model call on resume. If the provider
attempt was already metered when arrange commits were interrupted, the same
meter key prevents a second dispatch and the coordinator uses deterministic
layout. Execute and fill retain a fingerprint of each checked query and its
field and health evidence. Fill tries unused candidates in the same planned
section, then a project-scoped ingestion chart on a blank dashboard if it has
data. Publication validates the exact automatic assembly against the recorded
cutoff. The publisher rechecks live policy, suppression, and revision
authority before committing; a policy version change limits the run to
suggestions, and `off` stops automatic work.

## Pinned native gate

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B services/worker/dashboard/coordinator/tests/verify_observations.py
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B services/worker/dashboard/coordinator/tests/verify.py
```

The observations gate runs the production reader and inline refresh through
the coordinator's load stage. It verifies candidate generation, exact parser
era coverage, active fields and grouping policy, overlapping tenants, pending
event generations, both table precisions at the cutoff, absent evidence, a
late arrival after field-statistics publication, and deletion during a held
ClickHouse read.
[Observations fixture](../../services/worker/dashboard/coordinator/tests/verify_observations.py)

The coordinator regression gate uses Bind's pinned PostgreSQL and ClickHouse
images, committed migrations, runtime roles, and a loopback model. The driver
runs each Jobs boundary in a fresh process and exercises suggestion acceptance
through the existing application authority. It checks automatic revision,
suggest-only acceptance starting from an empty head, one model call across
resume, recorded cutoff and tenant scope, retry and abandonment, and stale
registry, head, and policy decisions.
[Coordinator fixture](../../services/worker/dashboard/coordinator/tests/verify.py)

Both coordinator gates passed with Mesh `61f423a8`, PostgreSQL 18.7, and
ClickHouse 26.3.72.6.
The planner transport and publication regression gates also passed, including
a registry change between validation and publication.
[Planner transport](dashboard-planning-transport.md) · [Publication gate](dashboard-publication.md)
