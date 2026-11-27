# T5.1.2 logs query kind

`Kinds.Logs.ScopedLogs` uses the existing `LogsQuery`, `LogsPage`, `LogRow`,
and `LogQueryError` types. Every call takes the authorized project ID and a
current `EventDeletionJournal` for that project. The executor takes a
`ClickHouseLogReader` configured with a read-role login.

- `compile_logs(project, journal, query, order)` returns the scoped project,
  SQL, and HTTP parameter bindings. `ScopedLogOrder` supports `History` and
  `Append(after_seq)`.
- `read_scoped_logs(reader, project, journal, query)` returns a `LogsPage` in
  descending timestamp and record sequence order.
- `read_scoped_logs_after(reader, project, journal, query, after_seq)` returns
  rows in ascending record sequence order. The live caller resolves the time
  window and validates the subscription with `Live.live_bounds`.

The compiler selects `RelationSource.LogRows` over the query's exact half-open
nanosecond range. Template filters take authorized storage IDs. The raw log
source has the built-in columns and `body`. Pending and superseded generations
apply to parsed event rows. The original log rows remain visible through those
corrections, subject to the deletion journal. [Query relation contract](query-relation.md)

## Verification

Run the fixture from the repository root with Docker Compose, Python 3, and the
pinned Mesh toolchain.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/logs/fixture/verify.py
```

The fixture builds a native Mesh executable and checks both SQL goldens and
their bindings. It then runs the executable on a disposable ClickHouse
26.3.72.6 instance with the committed storage migrations. The gate passed on
Mesh 0.1.8 at pin `61f423a8a32eff8ab929df84c10411b17e5ff088`.

- History and live results matched the canonical readers. The fixture checked
  exact nanosecond bounds, tied timestamps at the top of the `UInt64` range,
  and the 200-row page limit with one lookahead row.
- Two tenants used separate quota keys, and the scoped requests ran with
  `readonly=1`. A journal exclusion for one tenant left the other tenant's
  result visible.
- The event relation hid pending and superseded parses while the logs query
  retained the original records. The logs query omitted a lightweight-deleted
  row, honored record and whole-project journal exclusions, and rejected a
  mismatched or oversized journal.
- The scoped body search returned the expected rows with `idx_body_text`
  required. Typed filters preserved Unicode, control characters, and
  SQL-shaped values as data.

## Shared integration

The shared query IR dispatcher still needs to validate and lower external
`logs` into `LogsQuery` and resolve authorized template IDs. The service
callers need to supply a current deletion decision on every read. The fixture
supplies matching decisions directly to exercise their effects in ClickHouse.
