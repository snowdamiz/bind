# Chat tool arguments and read authority

`ChatToolContract.chat_tool_definitions` returns the ten model-visible function definitions. `decode_chat_tool_call` accepts the raw arguments string and checks the same outer keys, types, and exclusive choices. It rejects duplicate keys at every depth, tenant authority fields, and unrecognized tools. Each tool still checks its domain object with the repository's Query IR, ItemSpec, or rule validator. [Contract](../../services/api/chat/tools/chat_tool_contract.mpl)

| Tool | Arguments |
| --- | --- |
| `get_schema` | `query` or `event_id` |
| `run_query` | `ir` or `sql`, plus `purpose` |
| `search_logs` | Optional `text`, `filters`, `time`, and `limit` |
| `search_code` | `query`, `kind`, optional `path_glob` and `include_snippet` |
| `get_dashboard` | Optional `page_id` |
| `preview_item` | `item` without an ID |
| `save_item` | A UUID `preview_id`, plus `page_id` or `new_page_title` |
| `update_item` | `item_id` and a nonempty patch to editable paths |
| `create_alert` | `rule` and one to sixteen distinct `channel_ids` |
| `explain_item` | `item_id` |

`ChatToolScope` comes from the authenticated chat connection, owned thread, and fixed turn cutoff. `authorize_chat_tool_read` sets project, organization, and user scope inside a database transaction. It checks current membership, thread ownership, and deletion authority, and returns the deletion epoch. Tools that execute outside the database transaction must apply the corresponding exclusions and recheck the epoch before publishing results. The model receives no authority fields from the server. Save, update, and alert tools still need the separate confirmation path. [Read scope](../../services/api/chat/tools/chat_tool_scope.mpl)

## Verification

Four native contract tests passed with the pinned Mesh compiler. The PostgreSQL 17.11 gate exercised the scope with the `bind_api` role and verified two thread owners, foreign scope, membership revocation, record deletion epoch advancement, and project tombstones. Both fixtures removed their temporary executables and database. [Contract tests](../../services/api/chat/tools/tests/contract.test.mpl) · [Scope gate](../../services/api/chat/tools/tests/verify_scope.py)

The API manifest now links all ten tool packages. Their individual gates passed from the integration branch on the Bind Mesh pin, PostgreSQL 17.11 or 18.7, and ClickHouse 26.3.72.6 where used. The live dashboard save gate passed against the same query compiler and executor. The WebSocket turn loop still needs dispatch, the model guard, result storage, and confirmation before the tools can be called from chat. [Assembled API manifest](../../services/api/mesh.toml) · [Live dashboard regression](../../services/api/dashboard/tests/verify_saves.py)

```sh
MESH_RT_LIB_PATH=/path/to/libmesh_rt.a MESH_TEST_RT_LIB_PATH=/path/to/libmesh_test_rt.a \
  /path/to/meshc test services/api/chat/tools/tests
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/tests/verify_scope.py
```
