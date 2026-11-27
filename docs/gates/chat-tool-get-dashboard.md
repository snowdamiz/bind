# Chat tool `get_dashboard`

`GetDashboard.get_dashboard(pool, scope, invocation)` in `bind-chat-get-dashboard` takes the checked `ChatToolCall` and authenticated `ChatToolScope`. It checks membership, thread ownership, and deletion authority in the same read-only PostgreSQL snapshot as the dashboard head. The result reflects the live head at read time. [Entrypoint](../../services/api/chat/tools/get_dashboard/get_dashboard.mpl) · [Scope contract](chat-tool-contract.md)

The result contains ordered `pages`, `sections`, and `items` arrays. Section and item entries carry their placement IDs. A known `page_id` selects that page and its details. An unknown `page_id` returns the page list and the `truncated` flag. The SQL projects IDs, titles, descriptions, item primitives and archetypes, and ownership. Validation samples, queries, and compiled SQL stay in PostgreSQL.

The tool returns at most 60 items and caps the serialized projection at 3,000 UTF-8 bytes before redaction. When the cap applies, the tool keeps a prefix in page, section, and item order and sets `truncated`. The caller takes the decoded `JsonValue` through the turn's model guard and checks the final payload budget before publication. Chat dispatch and prompt framing sit outside this package.

## Verification

The native fixture passed with Mesh pin `61f423a8`, disposable PostgreSQL 17.11, and the cached PostgreSQL 18.7 image. It checks exact head projection against two tenants with overlapping IDs, stale scope, tombstones, fixed errors, and validation and sample canaries. It checks truncation with 75 items and multibyte text, and runs a title through the real model guard. The four parent contract tests and the shared scope gate also passed. [Native fixture](../../services/api/chat/tools/get_dashboard/tests/verify.py)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/get_dashboard/tests/verify.py
```
