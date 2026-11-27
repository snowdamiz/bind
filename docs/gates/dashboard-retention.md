# Saved retention dashboards

`POST /v1/projects/{project_id}/dashboard/query` accepts closed `retention` Query IR. The API resolves an actor, account, or registry entity ID against the cohort and return events. The compiler reads visible events in the authorized project and applies the query, cohort, and return filters against approved parser-era fields.

Each entity joins the cohort of its first matching anchor within the requested window. A return must follow the anchor and counts once per entity per UTC period. The response includes zero counts for observed periods without returns. Periods outside the window have no cells.

With `previous_period`, ClickHouse computes a second matrix over the preceding equal-length window in the same statement. Each window has its own anchors and cutoff. Saved validation samples include ordered cohort cells, and the dashboard displays both matrices.

## Verification

The authenticated gate ran pinned Mesh with PostgreSQL 17.11 and ClickHouse 26.3.72.6. It verified typed filters over a field that moved slots, actor and account binding checks, a registered alias, UTC hour and day cohorts, an independent previous period, and exclusion of pending, deleted, and foreign rows. It compared immutable save samples with the query response. [API and save fixture](../../services/api/dashboard/tests/verify_saves.py)

The standalone gate replays the legacy and typed IR compiler goldens and checks UTC hour, day, week, and month boundaries. The Chromium and WebKit suite distinguishes observed zeroes from unobserved periods and checks the comparison grid. [Compiler fixture](../../lib/query/kinds/retention/tests/verify.py) · [Browser fixture](../../web/e2e/dashboard-live.spec.ts)

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B lib/query/kinds/retention/tests/verify.py
python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-retention.spec.ts e2e/real-api.spec.ts
```
