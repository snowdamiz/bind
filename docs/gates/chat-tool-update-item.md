# T7.2 `update_item` preparation

`ChatUpdateItem.prepare_update_item` takes a checked `ChatToolCall` and the authenticated `ChatToolScope`. The dispatcher supplies the expected dashboard revision, zero-based call index, reserved query slots, and monotonic turn deadline. The draft contains the scope, revision, registry and deletion epochs, the replacement item, and the typed before-and-after diff. The idempotency key uses the turn ID and call index. [Mesh package](../../services/api/chat/tools/update_item/.mesh-package/mesh.toml) · [Entrypoint](../../services/api/chat/tools/update_item/.mesh-package/chat_update_item.mpl)

A patch replaces the supplied fields in a v1 snapshot. `null` removes `description` or `link`. The draft preserves item identity, pins, origin, provenance, and existing `user_modified` entries. It adds the top-level path of each changed field. Preparation uses the dashboard's six validation checks on the edited page, with the other page IDs available for links. A page that needs more than the reserved query slots, up to six, fails before execution. The tool uses the turn cutoff and dashboard reader limits. The snapshot limit is 1 MiB and the model diff limit is 64 KiB.

Each direct dashboard read uses `authorize_chat_tool_read` and `dashboard_user_can_edit` in one transaction. The tool checks the exact head and both epochs before each ClickHouse request and before returning a draft. Errors use fixed codes. The dispatcher passes `update_item_model_result` through the chat redaction guard before model delivery. The package ends at the in-memory draft. The confirmation path owns durable action storage, reauthorization, and publication against the expected head.

## Verification

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/pinned/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/update_item/tests/verify.py
```

The native fixture passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11, and ClickHouse 26.3.72.6. It used `bind_api` with the project and membership grants from the chat scope fixture. It checked the exact diff, ownership and provenance, missing and foreign items, edit permissions, closed patch keys, query and ownership limits, and head and epoch changes during held reads. It verified that preparation left the stored revisions and changelogs intact. [Native fixture](../../services/api/chat/tools/update_item/tests/verify.py)

Mesh sources live under `.mesh-package` because the pinned `meshc test` source copier skips hidden directories. The four parent contract tests and the parent PostgreSQL scope fixture also passed.
