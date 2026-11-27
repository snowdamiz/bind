# Dashboard suggestion storage and publication

The [Mesh package](../../services/worker/dashboard/suggestions/dashboard_suggestions.mpl) joins suggestion publication to the existing dashboard run lease, head revision, autonomy policy, and deletion authority. [Run store](dashboard-runs.md)

- The publication worker calls `stage_dashboard_suggestions` in the transaction that will finish the prepared run, before any revision write. Pass validated patches in priority order with their code-derived reasons, scores, and candidate keys. Keep the information needed to resolve each patch available to the acceptance caller. The store retains up to ten open offers per project for 30 days. A blank-slate layout can occupy one offer containing its ordered operations. The deferred database check rolls back offers unless the run finishes in the same transaction.
- `read_dashboard_suggestions` returns open offers to project editors and includes the revision against which each patch was offered. This is the revision published by the run when automatic changes and suggestions commit together, or the run's base revision otherwise.
- `dismiss_dashboard_suggestion` closes the offer and suppresses its candidate keys for 90 days. The ranking load stage can use `read_dashboard_candidate_suppressions` before scoring. Publication checks the same dismissal records before staging new offers.
- `accept_dashboard_suggestion` is the final database operation for a server-validated patch. The caller loads the stored patch, applies it to the expected revision, and checks the complete result through the existing dashboard validation path. Pass that validated snapshot, the generated changelog changes, and the registry and deletion epochs from validation. Postgres rechecks editor membership, the offer's state and expiry, and the authority epochs, then creates one immutable user revision and records the acceptance together. A retry by that editor returns the saved revision.

The publication and ranking callers still need to use this store. User deletions and reverted additions or renames need their own suppression producers. The acceptance authority rejects offers whose head changed while an editor was reviewing the patch. The gate exercises the database and Mesh store using synthetic validated snapshots.

## Native gate

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/worker/dashboard/suggestions/tests/verify.py
```

The gate passed on PostgreSQL 17.11 and Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`. It applies, rolls back, and reapplies the migration in a disposable cluster. It checks lease fencing, rollback of standalone offers, unchanged head in suggest-only mode, scoped editor access, the ten-offer cap, expiry, and concurrent dismissal. It also checks concurrent acceptance, stale head and registry refusals, deletion-epoch invalidation, and the effective head of a run that publishes automatic changes. [Gate fixture](../../services/worker/dashboard/suggestions/tests/verify.py)

## Suggestions inbox

The project’s **Suggestions** navigation opens the inbox. `GET /v1/projects/:project_id/dashboard/suggestions` returns open offers to editors with reason, score, change count, expiry in UTC, and expected revision. Offers with a materialized patch include a preview. **Review** is available while the offer still matches the live dashboard head. The stored patch and candidate keys stay server-side.

`POST /v1/projects/:project_id/dashboard/suggestions/:suggestion/accept` takes `{"expected_revision": null}` for an empty dashboard or the exact decimal revision string. The server replays the stored patch against that revision, validates the resulting dashboard, and publishes it under the editor’s identity. Repeating the accepted request returns its existing revision. `POST /v1/projects/:project_id/dashboard/suggestions/:suggestion/dismiss` takes `{}` and returns the same `dismissed` receipt on retry. Both actions require the current session, app origin, and CSRF token.

The API gate applies, rolls back, and reapplies the acceptance migration on PostgreSQL 17.11. It covers editor and CSRF checks, foreign offers, an invalid snapshot, stale heads, replay, and the project tombstone. Chromium and WebKit exercise keyboard dismissal and acceptance through the built app. The suggest-only fixtures cover creating an overview from an empty head and renaming an existing page, with the prior revision preserved. The separate live-save gate covers shared query validation on ClickHouse 26.3.72.6. [Browser test](../../web/fixture/dashboard-suggestions.live.spec.ts) · [Live-save fixture](../../services/api/dashboard/tests/verify_saves.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/dashboard/suggestions/verify.py --browser
```
