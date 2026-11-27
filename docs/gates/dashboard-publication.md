# T6.7 dashboard run publication

The run coordinator calls `DashboardPublication.publish_dashboard_run(pool, attempt, registry_epoch, base, plan, evidence, validation)`
after checkpointing fill. Pass the claimed attempt, the registry epoch recorded at load, the exact `PatchBase` read at admission, the trusted
`PlannerResponse`, and the `PatchEvidence` for that plan. For an automatic draft with changes, assemble it
using `dashboard_change_budget(attempt)`. Remove stored item validation metadata before running the
dashboard validator and pass its full output in `Some(ValidatedDashboardSnapshot { snapshot })`.
Run query validation before entering publication.
`PublicationOffers.refresh_patch_evidence` can refresh negative signals on the prepare connection before
reassembling a draft for validation. [Worker package](../../services/worker/dashboard/publication/dashboard_publication.mpl)

The first database action with publication authority takes the run fence. The publisher checks the live
base, refreshes negative signals, and assembles again with the locked disposition. The validated snapshot
must match the locked assembly except for the item's generated validation metadata. A changed assembly
with remaining automatic effects requires fresh validation. A policy downgrade stages suggestions
against the old head. When automatic changes and suggestions commit together, the stored offers bind to
the validated snapshot and revision returned by the CAS.

The transaction stages materialized offers, publishes the optional revision and its applied-effect
metadata, and finishes the run. The receipt records the actual count of staged offers, resolved
changelog operations, dropped operations, and offer materialization failures. Replaying a finished
publication reads the winning receipt while its deletion epoch is current. The run coordinator owns
trigger scheduling, stage execution, leases, retries, and Jobs registration.
[Run authority](dashboard-runs.md) · [Offer replay](dashboard-suggestions.md) · [Applied metadata](dashboard-negative-signals.md)

## Gate

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B services/worker/dashboard/publication/tests/verify.py
```

Run with `psql` on PATH and Bind's pinned PostgreSQL and ClickHouse images already available in Docker.
The gate uses the committed migrations and the runtime
worker, API, and dashboard reader roles. It runs candidate execution, snapshot validation, publication,
offer replay, and the acceptance authority. It checks exact persisted queries and effects, the automatic
budget, a reviewable blank-slate offer below the automatic score threshold, policy changes, a stale head,
lease takeover, deletion, a late suppression, and a failed final receipt after staging both effects.
It also checks the project lock before either write, release and retry, and idempotent replay.
The gate passed with Mesh `61f423a8`, PostgreSQL 18.7, and ClickHouse 26.3.72.6.
It removes its temporary build, database containers, and ClickHouse volume.
[Gate fixture](../../services/worker/dashboard/publication/tests/verify.py)
