# Inspect saved dashboard items

Saved dashboard items open the shared inspector with the effective Query IR, provenance, and freshness. The drawer uses the results already loaded for the item. It shows up to ten rows without issuing another query. A metric tile with a sparkline includes both statements, and a note uses the effective query for each scalar binding.

The authenticated dashboard query API returns the statement used for that result, its row count, and cache status. The SQL preview keeps parameters and visibility predicates while omitting bound values and runtime record membership lists. The log route adds this metadata when the request includes `inspect=1`. Historical log pagination and the normal Logs response keep their existing contract.

## Verification

The assembled API passed on pinned Mesh, PostgreSQL 17.11, and ClickHouse 26.3.72.6. The gate checks statement scope, exclusion of runtime record IDs and bound text, existing Logs responses, rejection of foreign projects, and the existing dashboard and timeline result contracts. [Native gate](../../services/api/dashboard/tests/verify_saves.py)

Chromium and WebKit passed 48 tests covering the saved dashboard, shared inspector, manual builder, and production bundle. The saved dashboard case verifies the active time range, cached statement, provenance, ten-row cap, keyboard focus, and no additional query. The log case verifies exact record IDs in the inspector before paginating. [Browser gate](../../web/e2e/dashboard-live.spec.ts)

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/dashboard-inspect.spec.ts e2e/dashboard-builder.spec.ts e2e/real-api.spec.ts
```
