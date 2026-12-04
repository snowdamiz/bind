# Logs query v0 (T1.8.4)

The Mesh package reads **historical** `logs` from a configured ClickHouse read role. The resolved `LogsQuery` uses the top-level nanosecond bounds and cursor of the [closed schema](schema/README.md). The `decode_resolved_logs_query` conversion is for inputs that have already passed that schema; it does not replace that validation. The authenticated project ID is a separate argument, never a query field. `resolve_logs_ir_query` converts the schema-validated logs IR relative, RFC 3339 or resolved time into that same typed query, using a supplied clock.

The reader adds both the project predicate and the row-policy setting to each request, sets `readonly=1`, disables redirects, and sends only closed filter operators and bound values. The search uses the canonical lower-case body token index. History is sorted by `(ts, rec_seq)` descending, uses an inclusive lower and exclusive upper bound, and reads one extra row to establish whether a continuation exists. The query also checks the row's expiry against the same expression as the canonical logs TTL, rather than waiting for physical TTL cleanup.

## Run the fixture

Use the compiler and runtime archives from the exact recorded `vendor/mesh` revision. With the pinned ClickHouse image already available locally:

```sh
export MESH_RT_LIB_PATH="$PWD/.build/toolchain/lib/libmesh_rt.a"
export MESH_TEST_RT_LIB_PATH="$PWD/.build/toolchain/lib/libmesh_test_rt.a"
.build/toolchain/bin/meshc test lib/query/tests/log_bounds.test.mpl
.build/toolchain/bin/meshc test lib/query/tests/logs_input.test.mpl
.build/toolchain/bin/meshc verify lib/query --json
python3 -B lib/query/fixtures/clickhouse/run.py --meshc .build/toolchain/bin/meshc
```

The fixture creates its own container, uses the canonical local server configuration and landed table DDL/roles (not the unrelated materialized rollup view), and checks both requested and observed loopback bindings before accessing it. It seeds ordinary synthetic rows in two projects and checks each project's exact positive membership using the compiled reader. It also checks ordinary filters, search, time, paging and expiry. It uses no production data or service credentials and removes its disposable container after the run.

## Scope boundary

`read_fixture_logs` is intentionally not wired to the service or other callers. This is only the T1.8.4 component witness on a disposable fixture with no deletions or privacy changes. Authenticated service authorization, current deletion-journal and privacy visibility, all-generation event visibility, rollup selection, broader Query IR execution and T5.1.2 remain separate held work. It must not be activated as a production read path without those qualified controls.
