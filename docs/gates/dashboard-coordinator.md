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

The caller supplies a scoped query executor, a cutoff-aware observations
reader, the relevant repository if known, a field-statistics reader for inline
first-run refresh, and current model-processing policy, allowed endpoints, and
spend limits. The profile stage reads the selected project's saved profile.
The load stage merges statistics for the recorded cutoff. The observations
reader supplies the authorized archetype catalog inputs, volume, usage,
retirement evidence, and scope choices. The parent deployment owns the signal
sources, Jobs enqueue and scheduling, reader credentials, and configured
policy.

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
  python3 -B services/worker/dashboard/coordinator/tests/verify.py
```

The gate uses Bind's pinned PostgreSQL and ClickHouse images, committed
migrations, runtime roles, and a loopback model. The driver runs each Jobs
boundary in a fresh process and exercises suggestion acceptance through the
existing application authority. It checks automatic revision, suggest-only
acceptance starting from an empty head, one model call across resume, recorded
cutoff and tenant scope, retry and abandonment, and stale registry, head, and
policy decisions. [Gate fixture](../../services/worker/dashboard/coordinator/tests/verify.py)

Passed with Mesh `61f423a8`, PostgreSQL 18.7, and ClickHouse 26.3.72.6.
The planner transport and publication regression gates also passed, including
a registry change between validation and publication.
[Planner transport](dashboard-planning-transport.md) · [Publication gate](dashboard-publication.md)
