# Chat save_item draft

`SaveItem.prepare_save_item` takes a checked `ChatToolCall`, a trusted
`ChatToolScope`, and a zero-based call index from 0 through 9. The preview
adapter returns the stored ItemSpec, its owning scope, and its deletion epoch.
Both adapters receive the authorized scope and current deletion exclusions.
Import the package from `save_item/.mesh-package`. The explicit package path
keeps its sources out of the pinned compiler's shared contract test scan.
[Mesh entry point](../../services/api/chat/tools/save_item/.mesh-package/save_item.mpl)

The draft uses the current dashboard revision. It appends the item to the
first section of the selected page and creates an Overview section when
needed. A new page uses the requested title and follows the existing pages.
The draft carries the exact expected head, the turn ID and call index, and the
validated snapshot with user ownership and chat provenance. The model receives
only a pending-confirmation status or a fixed error code.

Preparation checks thread ownership and dashboard edit permission in
PostgreSQL. After the preview and validation reads, it rechecks permissions,
the deletion and registry epochs, and the head. The confirmation path owns
the durable write and must reauthorize the draft and compare the expected head.
Production preview storage and confirmation integration are outside this gate.
Validation supports the ItemSpecs accepted by the current dashboard validator,
whose query schema covers Query IR.

## Verification

The fixture passed as `bind_api` with the pinned Mesh compiler on PostgreSQL
17.11 and the cached PostgreSQL 18.7 image. It exercised both page targets,
foreign and missing previews, viewer denial, concurrent authority changes,
dashboard limits, and unchanged revision tables during preparation. The
fixture uses synthetic preview lookup, query compilation, and query execution.
Registry and revision reads use PostgreSQL. The shared contract and scope
checks also passed. [Fixture](../../services/api/chat/tools/save_item/fixture/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/save_item/fixture/verify.py
```
