# T7.3 chat result store

`bind-chat-result-store` stores query results and preview drafts. Migration
`20261127093010_chat_result_store` binds each turn to a stored ask through its
project, user, thread, and request ID. PostgreSQL assigns the turn cutoff and
captures the current registry and deletion epochs. The repository checks exact
project membership and holds the authority locks through lookups and writes.
[Repository](../../services/api/chat/result_store/chat_result_store.mpl) · [Migration](../../db/migrations/postgres/20261127093010_chat_result_store.up.sql)

| API | Contract |
| --- | --- |
| `open_result_turn(pool, ResultThread, request_id)` | Returns the persisted `ResultTurn` with its `ChatToolScope` and `ResultBasis`. The caller supplies the thread from authenticated state and the ID of a stored ask. |
| `reserve_result_call(pool, turn, call_index, kind, checked_arguments)` | Returns a thread-local `rN` and, for previews, a UUID. Reuse the same index from 0 through 9 and the same checked argument bytes on retry. `published` reports whether a result already committed. |
| `publish_query_result(pool, call, QueryResultInput)` | Stores the executed query and absolute nanosecond bounds, bounded web evidence, and the optional model projection. |
| `publish_preview_draft(pool, call, PreviewDraftInput)` | Stores the original ItemSpec and ordered per-binding query evidence. The adapter passes the source `ChatToolScope` and both epochs from `PreviewDraft`. |
| `read_web_result(pool, ResultThread, rN)` | Returns typed result kind and exact web JSON for an authenticated result route. |
| `read_query_evidence(pool, ResultThread, rN)` | Returns the stored query and absolute bounds for re-execution, while the original authority is current. |
| `read_model_result(pool, ResultThread, rN)` | Returns the optional `QueryProjection.run_query_model_json` envelope for the chat redaction guard. |
| `grounding_result(StoredModelResult, guarded_rows)` | Builds an `ExecutedAnswerResult` using the rows and positions passed to the model. Preserves exact numeric tokens, including quoted ClickHouse numbers, and binds redacted text. |
| `lookup_preview_draft(pool, turn, preview_id, deletion_epoch)` | Returns an unexpired ItemSpec, its original scope, and both epochs for the `SaveItemPreview` adapter. An earlier turn in the same thread can supply the preview. |
| `purge_expired_results(pool, limit)` | Removes up to 1,000 expired payloads per call as `bind_worker`. |

The ledger accepts typed wire inputs so it can build independently of the
execution packages. Serialize columns and positional rows with the same cell
encoding as `QueryProjection`. A query can have 5,000 web rows and 64 columns.
The model projection must match an exact prefix of up to 50 rows and fit in
2,000 UTF-8 bytes. A preview can retain up to six bindings of 5,000 rows each.
Each web payload has an 8 MiB limit. The database stores plain JSON to preserve
row order and number lexemes. Compiled SQL and preview execution evidence are
available on the web side. [Wire types and validation](../../services/api/chat/result_store/result_wire.mpl)

Payloads become unreadable 24 hours after publication. The execution adapter
can supply an earlier `source_expires_ns` for rows with a shorter source
retention deadline. The first successful publication fixes the payload and its
expiry. Identical retries reuse it, including after cleanup. Changes to the
call arguments, kind, or published payload return conflicts. Expiry cleanup
retains the allocation and executed query descriptor. The later integration
owns the maintenance schedule, source retention deadline calculation, and
re-execution.

## Verification

The native two-tenant fixture passed on PostgreSQL 17.11 with Mesh 0.1.8
at `61f423a8a32eff8ab929df84c10411b17e5ff088`. It applied the ledger migration
as a non-superuser without `BYPASSRLS`, ran repository calls as `bind_api`, and
ran expiry cleanup as `bind_worker`.

- Concurrent calls reused the same turn cutoff and reservation. Distinct calls
  received distinct thread-local IDs. Deleting an ask preserved the thread's
  allocation counter.
- A UInt64 value of `18446744073709551615` and the decimal
  `123456789.12345678901234567890` survived storage and checked substitution.
  The checker rejected the same decimal written as bare prose.
- The fixture exercised the row limits, exact IDs, preview lookup from a later
  turn, and foreign thread, user, and tenant access.
- Held membership and registry writes fenced a waiting lookup. A committed
  record deletion invalidated older rows and previews. Pending actor deletion
  and project deletion denied access.
- An injected deferred commit failure left no payload or publication marker.
  The fixture checked the exact expiry interval, shorter source expiry, cleanup,
  replay after cleanup, and migration rollback with the original asks intact.

All seven grounding tests and all four isolated tool contract tests passed.
The direct contract test command reproduced the existing nested-package
`Alerts.Spec` import failure in a clean archive of `ce4df1a`.
[Native fixture](../../services/api/chat/result_store/fixture/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
	PG_BINDIR=/path/to/postgresql-17/bin \
	python3 -B services/api/chat/result_store/fixture/verify.py
```
