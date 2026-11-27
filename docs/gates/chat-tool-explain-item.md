# Chat `explain_item`

`ChatExplainItem.run_explain_item(pool, scope, invocation)` accepts a checked
`ChatToolCall` and the authenticated `ChatToolScope`. It reads the item as of the
turn cutoff if the item is still on the current dashboard. A missing item returns
up to five authorized titles ranked by item ID prefix. The tool reads PostgreSQL
under `authorize_chat_tool_read` and rechecks the read authority before returning
JSON for the chat runner's redaction and framing. [Entrypoint](../../services/api/chat/tools/explain_item/chat_explain_item.mpl)

The model gets the projected ItemSpec, provenance, query summary, validation
metrics, and up to eight changes from the latest 64 eligible dashboard revisions.
The compact JSON is capped at 2,500 UTF-8 bytes. Sample rows are limited to ten and
contain only approved numeric or boolean aggregate columns and nulls. Samples
require current references and a matching `validation.basis.registry_epoch`
and `validation.basis.deletion_epoch` on the stored execution. The current
dashboard writer stores neither epoch, so its items return empty sample arrays.
[Validation writer](../../lib/query/dashboard_validation/dashboard_validation.mpl)

The native fixture passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and
disposable PostgreSQL 17.11 as `bind_api`. It covered the cutoff, history limits,
two tenants, thread and membership checks, item and field retirement, deletion
authority, fixed database errors, and SQL, slot, and sample canaries. It exercised
sample publication with a fixture that stamps both epochs. The parent package's
four contract tests also passed. [Fixture](../../services/api/chat/tools/explain_item/fixture/verify.py) · [Contract tests](../../services/api/chat/tools/tests/contract.test.mpl)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/tools/explain_item/fixture/verify.py
```
