# Logical SQL execution

`LogicalSql.LogicalSql.run_logical_sql` takes model SQL and a service-owned scope. Build the scope
from the authorized project's current query catalog, registry names, visibility
snapshot, deletion journal, and half-open read window. Pair each event name
with its registry ID and storage ID. Pair each field name with its resolved
catalog field ID. Use the `bind_chat` reader on ClickHouse 26.3.72.6.

The executor checks the model's `EXPLAIN AST` response before compiling any
views. It builds CTEs for the referenced views using `QueryRelation.compile_relation`. Each CTE
exposes the logical columns and inherits the scoped relation's time, tenant,
visibility, and deletion predicates. Event names are lowercased and characters
outside ASCII letters, digits, and underscores become underscores. A collision
with another event name, `logs`, or a reserved storage name appends the final
four characters of the event ID. The executor rejects unresolved collisions.

The executor explains the assembled SQL and checks the generated CTEs against
the expected physical sources. It compares the remaining AST with the admitted
model AST. Both checks and execution send the same tenant setting, quota key,
and `readonly=1` under the existing chat role. Execution uses the same SQL and
bindings as the second check and returns ClickHouse JSONCompact.

## Supported SQL

- Start with `SELECT` or a leading `WITH` list of
  `name AS (SELECT ...)` declarations. Each declaration can use logical views and prior CTEs.
  The final SELECT and its subqueries can use the full list.
- Use explicit `UNION` branches, inline `OVER (...)` window definitions, and the
  allowlisted functions in `ast.mpl`. An `IN` expression takes values or a checked subquery.
- Use simple identifiers in quoted names and single-line unescaped string
  literals (`''` for embedded quotes) without ` (alias ` or ` (children ` framing.
  ClickHouse prints identifiers, aliases, and single-quoted table names
  unescaped in its line-based AST response. The lexical check keeps identifier
  and string text from changing the shape of that response.
- The executor rejects nested, recursive, materialized, and scalar `WITH`
  forms, and named `WINDOW` clauses (whose definitions ClickHouse 26.3.72.6
  omits from `EXPLAIN AST`). It also rejects table functions, physical table
  references, unknown AST nodes, settings, and output clauses.

The executor caps model SQL at 16 KiB, assembled EXPLAIN SQL at 192 KiB, and
each AST at 4,096 nodes and 1 MiB. Each EXPLAIN has a 2-second HTTP timeout.
Execution has a 12-second HTTP timeout and an 8 MiB response cap. The existing
`bind_chat` settings profile supplies the server-side limits.

## Run the isolated fixture

Use a Mesh compiler built from the Bind pin and the official ClickHouse
26.3.72.6 binary. The fixture starts a disposable server on loopback and
applies the repository's ClickHouse migrations. [ClickHouse release](https://github.com/ClickHouse/ClickHouse/releases/tag/v26.3.72.6-lts)

~~~sh
MESHC=/path/to/meshc CLICKHOUSE_BIN=/path/to/clickhouse \
	python3 -B lib/query/logical_sql/fixtures/verify.py
~~~

The fixture stages byte-for-byte copies of the executor and the Mesh modules
it imports. At the parent commit, a package-wide build reaches conflicting
`ColumnType` definitions in the scalar and breakdown modules.

## Verification

The fixture ran on Darwin arm64 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and the official
ClickHouse 26.3.72.6 macOS arm64 release. The downloaded release asset had
SHA-256 `5d491ba1feb663fdfdeb9c9f2011c9afa3f628e8a7e0da8e3e4c7ef9a228e7ef`.

- All 39 ClickHouse migrations applied to the disposable server.
- 15 queries passed both AST checks and returned the expected rows or
  columns, including inline `OVER (...)` windows. The two-project seed
  exercised pending, unpublished, superseded, journal-removed, out-of-window,
  and foreign rows.
- 33 parser or AST policy denials stopped after one EXPLAIN (including
  single-quoted unauthorized tables and named `WINDOW` clauses). 17 input and
  scope denials stopped before EXPLAIN (including single-quoted AST framing
  attempts). Three modified assembled AST responses stopped after two EXPLAINs.
  The HTTP trace found zero execution requests across all 53 denials.
- Direct `bind_chat` controls returned one project's rows and rejected a missing
  tenant setting, a tenant override, and a system table read.
