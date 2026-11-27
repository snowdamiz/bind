# Saved table drill-down

A grouped table can open Logs with the selected group, the source scope, and the exact server-resolved query window. The item’s `row_link` or `link` selects which context to carry. Selected values intersect existing predicates, so clicking a service narrows a multi-service filter. The Other bucket and groups that Logs cannot represent have no link.

An event table can open the timeline for a projected actor or account. The request carries the selected identity, the authorized source event IDs, the requested filters, and the exact nanosecond bounds. Empty identities have no link.

## Verification

Chromium and WebKit passed the saved dashboard, table, and timeline tests. The table test follows a link by keyboard and verifies the actual Logs request, including a one-nanosecond start offset and the narrowed service filter. The timeline test clicks a row with a Unicode actor and verifies the typed request. [Browser tests](../../web/e2e/dashboard-live.spec.ts)

The pinned API gate checks the event row and window contract on PostgreSQL 17.11 and ClickHouse 26.3.72.6. [API gate](../../services/api/dashboard/tests/verify_saves.py)

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-table.spec.ts e2e/primitive-entity_timeline.spec.ts e2e/real-api.spec.ts
```
