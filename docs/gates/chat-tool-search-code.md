# Chat code search

`CodeSearch.run_search_code(pool, scope, invocation)` takes a checked `ChatToolCall` and the authenticated `ChatToolScope`. It authorizes the read with `authorize_chat_tool_read` in the same read-only PostgreSQL snapshot as the search. The server returns typed hits or a fixed outcome. Pass `CodeSearch.code_search_model_data` through the chat context fence and LLM redaction guard before a model call. [Mesh entrypoint](../../services/api/chat/tools/search_code/code_search.mpl)

Search selects each linked repository's latest published default-branch manifest at the turn cutoff. Text matches literal substrings in skeleton literals or hole expressions. Symbol and caller searches use exact names. Event search uses exact template-to-call-site facts. Event IDs and names also require a parser publication at the cutoff. The repository-relative glob supports `*`, `?`, and a whole-segment `**`. PostgreSQL filters before the 20-hit cap. Each hit carries a preview of up to 240 characters and a GitHub permalink built from verified repository names, the manifest SHA, and the encoded indexed path. [PostgreSQL migration](../../db/migrations/postgres/20261127090233_chat_code_search.up.sql)

The index publisher must populate the three search tables after verifying the linked repository and resolving import, callee, and template facts. This gate uses the production database roles and fixture publications. The checkout index on the parent alone yields empty hits for linked repositories until the publisher is connected.

Snippet requests keep the indexed hits and report `unavailable` for up to three candidates. A future `code_fetch` handoff needs the verified installation and repository IDs, exact commit and path, and the server-owned turn scope. The worker must apply the path deny list, redaction, and the 80-line and 8-KiB limits. The caller must recheck deletion authority and the epoch before returning external results. This package made zero provider requests and GitHub writes.

## Verification

The native fixture passed on pinned Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` with PostgreSQL 17.11 and the cached PostgreSQL 18.7 image. It checked all search kinds, tenant and thread isolation, membership revocation, deletion authority, the turn cutoff, missing repositories, permalink encoding, invalid globs, fixed database errors, and result bounds. Both runs rolled back and reapplied the migration with the call-site index intact. The four parent contract tests and the parent scope gate also passed. [Native PostgreSQL fixture](../../services/api/chat/tools/search_code/tests/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  PATH=/path/to/postgresql/bin:"$PATH" \
  python3 -B services/api/chat/tools/search_code/tests/verify.py
```
