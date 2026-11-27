# Dashboard entity timeline

`POST /v1/projects/{project_id}/dashboard/query` accepts `entity_timeline` Query IR with a concrete `entity_value`. It reads visible events for the actor or account and applies typed filters. A registry entity ID resolves through approved parser eras. Project scope with a registry entity ID selects events with its active binding, up to the catalog's 64-event limit.

The response orders events by timestamp and record sequence in the requested direction. A continuation sends an envelope with `query` set to the original IR and `page_after` set to the returned `next_cursor`. Set `query.time` to the response's absolute `window` for each continuation. Both cursor values are decimal strings. Dashboard saves persist the closed Query IR and sample the first page. Sample text uses `␀` for NUL bytes so PostgreSQL can store it.

## Verification

The native API gate used PostgreSQL 17.11 and ClickHouse 26.3.72.6. It verified two event types, exact `UInt64` pagination at a tied timestamp, typed filters over a registered entity, tenant scope, and exclusion of pending and deleted rows. The save gate verified that the validation sample excludes the lookahead row and stores NUL bytes as `␀`. [API and save fixture](../../services/api/dashboard/tests/verify_saves.py)

The compiler fixture verified exact SQL and bindings, two tenants, both cursor bounds, and pending, superseded, and removed rows. The browser suite verified the saved window, server order, and continuation in Chromium and WebKit, alongside theme and state snapshots. [Compiler fixture](../../lib/query/kinds/entity_timeline/fixture/verify.py) · [Browser fixture](../../web/e2e/dashboard-live.spec.ts)

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B lib/query/kinds/entity_timeline/fixture/verify.py
python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-entity_timeline.spec.ts e2e/real-api.spec.ts
```
