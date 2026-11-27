# Event rows query

The `bind-query` package exposes two functions in `Kinds.Rows.Rows`.

- `compile_rows(scope, query)` returns the SQL statement, HTTP parameter bindings, and tenant project ID.
- `read_rows(reader, scope, query)` compiles and executes the page with the configured ClickHouse event reader. Use a dashboard read-role login. The compiled project ID supplies both the tenant setting and the quota key.

`RowsScope` takes the authorized project and event storage IDs, the absolute half-open nanosecond window, the visibility snapshot, and the current deletion decision. `RowsQuery.fields` takes authorized `ResolvedReadField` values with the parser-era bindings. The shared compiler applies these inputs to the relation before the outer query projects or pages it. [Query relation contract](../../../../docs/gates/query-relation.md)

Each `EventRow` carries the event ID and a cursor with its Unix nanosecond timestamp and record sequence. The `columns` and `fields` lists contain the selections in request order. Registry fields keep their logical IDs and the relation's aliases, starting at `f0`. Missing values are `None`. Registry timestamps use integer Unix milliseconds. JSON registry values retain their stored text. Unsigned IDs and sequences and signed 64-bit values travel from ClickHouse as decimal strings before Mesh decodes them.

Pages sort by timestamp and record sequence, both descending. The limit accepts 1 through 200 rows. `next_cursor` exists when a further row is visible. Pass it as `page_after` with the same event selection and absolute window to continue. Each page uses the visibility and deletion decisions supplied for that call.

The dashboard API uses `compile_rows_selection` for external Rows Query IR.
It applies typed filters and ordering, returns only the selected columns,
and accepts a result limit from 1 to 10,000. The dashboard pages through
that bounded result in the browser. [Dashboard verification](../../../../docs/gates/dashboard-rows.md)

## Verification

Run the fixture from the repository root with Docker Compose and the pinned Mesh toolchain. Set `MESHC` if the toolchain is outside `.build/toolchain/bin`.

```sh
python3 -B lib/query/kinds/rows/fixture/verify.py
```

The fixture compares the first and continuation SQL against the goldens, then runs the compiled Mesh reader against ClickHouse with the committed migrations and dashboard role. The fixture creates and removes its own container and volume.

```text
PASS: first, next, and dashboard golden SQL, typed bindings, narrow projection, compiler rejections
PASS: ClickHouse 26.3.72.6, bind.events ReplicatedMergeTree
PASS: cutover, pending/orphan/superseded visibility, typed aliases, exact 64-bit values, and tied keysets
PASS: both tenants, record and whole-project deletion, half-open range, and unrequested fields absent
PASS: maximum page has 200 rows and continues to the final row
```
