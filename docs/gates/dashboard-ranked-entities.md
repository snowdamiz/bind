# Saved dashboard entity rankings

`POST /v1/projects/{project_id}/dashboard/query` accepts closed `entities` Query IR. The API resolves active event, field, and entity IDs under the authorized project. A named entity can use the actor slot in one event and the account slot in another. Both ranking and timeline reads use the approved binding for each event.

The current window determines the rank and membership. Previous-period values describe those same identities and are null when an identity had no qualifying rows. Measures and formulas travel as decimal strings, including integer values beyond JavaScript's safe range. Validated saves keep the same measure representation in sampled rows.

An entity row with a configured timeline link carries the event source, exact nanosecond window, and selected filters. The timeline checks the link before issuing a query and uses the existing authenticated pagination path.

## Verification

The API gate passed on pinned Mesh, PostgreSQL 17.11, and ClickHouse 26.3.72.6. It covered mixed actor and account bindings for a named entity, local and global filters, named formulas, previous-period membership, sort order, exact integer values, and saved samples. Pending, deleted, and foreign rows were excluded. Invalid registry references and ranking options failed before a ClickHouse request. [API gate](../../services/api/dashboard/tests/verify_saves.py)

Chromium and WebKit exercised the ranked-row link with a Unicode identity and a boolean registry predicate. The browser displayed `9,007,199,254,740,997`, opened the matching timeline with the exact time bounds, and rejected an invalid project filter without an API request. The targeted suite also compared the existing entity list and timeline snapshots and checked that the production bundle excludes fixture code. [Browser gate](../../web/e2e/dashboard-live.spec.ts)

```sh
export MESHC=/path/to/pinned/meshc
export MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a
python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-entity_list.spec.ts e2e/primitive-entity_timeline.spec.ts e2e/real-api.spec.ts
```
