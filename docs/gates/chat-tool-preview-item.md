# T7.2 chat item preview

`PreviewItem.preview_item` takes a checked `ChatToolCall`, the authenticated
`ChatToolScope`, and the turn's remaining query budget and monotonic deadline.
It checks ItemSpec shape, active references, compilation, execution, and display
health. PostgreSQL reads share a read-only transaction with
`authorize_chat_tool_read`. The tool rechecks authority before the first ClickHouse
read and after each successful response. [Preview package](../../services/api/chat/tools/preview_item/preview_item.mpl)

The caller carries forward the returned budget on every outcome. Each query
requires room for the one-billion-row server limit. Each result
has at most 5,000 rows. A successful response charges measured scan rows. An execution failure charges the full allowance.
ClickHouse checks scan limits by block, so physical scans can overshoot.

The returned draft retains its scope, authority, and per-query evidence for
the thread ledger. The model payload contains fixed status metadata. The web
card can use the result rows and duration and can render the compiled statement
through the API query inspector. The caller assigns result and preview IDs and
runs the model redaction guard. Dashboard fit covers measured per-query limits.
Page refresh budgets and revision creation belong to the save path.

## Verification

The native gate passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`,
PostgreSQL 17.11, and ClickHouse 26.3.72.6. It checked malformed drafts,
retired and foreign references, thread ownership, scan and result limits,
the turn deadline, and a deletion during a held response. Live Series and
scalar note bindings exercised the chat reader roles, fixed cutoff, deletion
exclusions, health checks, and model payload. The gate injected response
metrics for scan and result overflow cases and verified zero dashboard writes.
The assembled dashboard save and worker execution gates passed against the
shared query adapters. [Preview fixture](../../services/api/chat/tools/preview_item/tests/verify.py) · [Dashboard save fixture](../../services/api/dashboard/tests/verify_saves.py) · [Worker execution fixture](../../services/worker/dashboard/execution/tests/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/preview_item/tests/verify.py
```
