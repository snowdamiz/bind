# Saved dashboard funnels

`POST /v1/projects/{project_id}/dashboard/query` accepts closed `funnel` Query IR. Every step resolves to an authorized event, and the participating events must share an approved actor or account binding. Query filters apply to every step. A step's `where` filters apply only to that step.

The API returns cumulative entity counts for the ordered steps. Step labels come from the IR and default to the registry event ID. With a breakdown, each qualifying start opens a path in its group. A person counts once per group at each step reached, including in a separate group for missing values.

With `previous_period`, the same statement reads two independent funnels over adjoining equal-length windows. A path cannot cross from one window to the other. The saved revision keeps the query and sampled step counts.

## Verification

The authenticated fixture runs pinned Mesh, PostgreSQL 17.11, and ClickHouse 26.3.72.6. It checks repeated steps, two event types, the conversion window, tied timestamps, typed filters over parser-era slots, missing groups, and current and previous counts. Foreign, deleted, and pending rows stay outside both counts. A step whose event lacks an approved entity binding fails before any ClickHouse read. [API and save fixture](../../services/api/dashboard/tests/verify_saves.py)

Chromium and WebKit verify that saved funnels display the query's conversion window, step labels, group counts, conversion percentages, and previous period. The suite also compares the existing funnel snapshots. [Browser fixture](../../web/e2e/dashboard-live.spec.ts)

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B lib/query/kinds/funnel/fixtures/verify.py
python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-funnel.spec.ts e2e/real-api.spec.ts
```
