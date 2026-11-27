# Chat result HTTP route

`GET /v1/projects/:project_id/chat/threads/:thread/results/:result` reads a
committed result for the signed-in thread owner. The path uses a canonical
decimal project ID, a lowercase thread UUID, and a result ID from `r1` through
`r999999999`. The route uses the browser session cookie and current project
access. A supplied `Origin` must match the app origin. Responses use
`Cache-Control: no-store` and `Vary: Origin`.

A `200` response has `kind`, `result_id`, and a `data` object.

- `kind: "query"` returns `columns` with names and types, positional `rows`,
  `row_count`, `duration_ms`, and `compiled_sql`.
- `kind: "preview"` returns `fits_dashboard_limits` and the ordered `results`
  array. Each result has a `binding` name and `rows`, with `compiled_sql` and
  `duration_ms` when present.

`GET /v1/projects/:project_id/chat/threads/:thread/results/:result/previews/:preview`
returns the same preview data together with `preview_id` and the validated
draft `item`. The draft has the v1 ItemSpec shape without a saved item ID.
The item and its rows come from one committed preview. Both request IDs must
match that preview, and the current registry, deletion, and expiry checks
apply to the complete response. The browser can use the draft and the
original query results to render and inspect the preview.

`401 unauthenticated` requires sign-in. `403 origin_mismatch` requires the app
origin. `404 chat_result_not_found` covers invalid IDs, inaccessible projects
or threads, and results that are uncommitted, expired, or stale under the
registry or deletion authority. `503 chat_result_unavailable` covers read
failures. [Route](../../services/api/chat/result_route.mpl) · [Ledger](chat-result-store.md)

## Integration and verification

The route and dispatcher use the same `bind-chat-result-store` declaration in
`services/api/mesh.toml`. Keep one copy when applying both changes.

The fixture builds the assembled API, publishes ledger results as `bind_api`,
and reads them over HTTP against disposable PostgreSQL. It checks the public
JSON, exact decimals, a 5,000-row preview, origin and session behavior, and
project and thread isolation. Preview details require the correct ID pair
and the canonical item shape. An older incomplete draft still uses the
existing rows-only route. Expired rows and results with stale registry or
deletion epochs return `404` while the payloads still exist in PostgreSQL.
The assembled fixture passed on Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`
and PostgreSQL 17.11.
The native ledger fixture also passed. [HTTP fixture](../../services/api/chat/tests/verify_result_route.py) · [Ledger fixture](../../services/api/chat/result_store/fixture/verify.py)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
	PG_BINDIR=/path/to/postgresql-17/bin \
	python3 -B services/api/chat/tests/verify_result_route.py
```
