# Chat run_query verification

Add `services/api/chat/tools/run_query/.package` as the `bind-chat-run-query` dependency.
The pinned Mesh test runner copies nested sources without their manifests. The hidden package
directory keeps those sources out of the parent contract tests.

## Turn handoff

The turn owner calls `QueryBudget.reserve_run_query(scope, budget)` before dispatch. It replaces
the balance with the returned balance before it starts another worker. Each reservation deducts
one of at most six queries and one billion of at most three billion scan rows. The turn owner
credits `unused_scan_rows` from a successful result and retains the charge on failure.

`RunQuery.run_query(pool, executor, reservation, invocation, result_id)` takes a checked
`ChatToolCall`, a dedicated `bind_chat` executor with optional `bind_chat_long` credentials, and
a result ID assigned by the parent ledger. PostgreSQL reads owned by this tool authorize project,
organization, user, and thread in the same transaction. Existing catalog and IR compiler
helpers use their scoped transactions. The tool checks membership, registry epoch, and deletion
epoch before data execution and again before return.

Store `output.web` with the returned `deletion_epoch` in the ledger. Pass the optional
`output.model` through `QueryProjection.run_query_model_json` and the existing model redaction
guard. The web evidence includes compiled SQL. Scan accounting stays with the turn owner.

## Limits

- Relative IR uses the exact turn cutoff. Absolute IR rejects a later end. Logical SQL has a
  30-day window ending at the cutoff and rejects clock functions such as `now()`.
- Logical SQL uses the pinned AST allowlist and supports up to 64 registered event names,
  20 referenced views, and 32 live field bindings across referenced events. Logs IR uses
  the scoped logs compiler's 200-row limit.
- The executor accepts up to 8 MiB of ClickHouse JSON. The tool returns up to 5,000 web rows
  and 64 columns. An engine overflow fails the read.
- The model receives a prefix of up to 50 rows within 2,000 encoded UTF-8 bytes. If the
  metadata alone exceeds that budget, the tool returns the web evidence with an absent model
  projection. Fixed error codes, paths, and messages omit database diagnostics.

## Gate

The fixture passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`, ClickHouse
26.3.72.6, and both PostgreSQL 18.7 and 17.11. All four existing chat contract tests passed
on the same Mesh pin.

The fixture checks two tenants, both reader roles, the exact cutoff, physical event visibility
and record exclusions, and a deletion committed during a successful ClickHouse read. It also
checks both AST passes, unsupported inputs, row and byte limits, query admission, and an
in-flight deadline. The scan ceiling check reads the active engine settings and exercises the
application reservation on bounded data. The fixture removes its temporary binaries,
containers, and database state. [Native fixture](../../services/api/chat/tools/run_query/fixture/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B services/api/chat/tools/run_query/fixture/verify.py
```

The default uses the cached PostgreSQL 18.7 image. Set `PG_BINDIR` to the PostgreSQL 17.11
binary directory to repeat that run.
