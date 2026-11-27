# Retention query compiler

`Kinds.Retention.Retention.compile_retention(project_id, visibility, journal, query)`
returns a `ScopedRelation!String` with the SQL, project ID, and bound parameters.
Supply the project and event IDs from the authorization and registry decisions,
plus the current `EventVisibilitySnapshot` and `EventDeletionJournal` for that
project. Execute with the returned project ID as the ClickHouse tenant setting and
quota key under a read-only dashboard role.

`RetentionQuery` selects `Actor` or `Account` and a UTC calendar period of `Day`,
`Week`, or `Month`. Weeks start on Monday. Set `periods_shown` from 1 to 10,000.
The observation window is `[read_window.from_ns, read_window.until_ns)`. The
anchor window starts at the same instant and ends at the exclusive
`cohort_until_ns` cutoff, which can equal the observation end.

Each nonempty entity key enters the cohort of its first visible anchor event in
the anchor window. A return requires a strictly later timestamp and can use the
same event type as the anchor. The compiler groups by entity key and calendar
period before counting returns, so repeated returns contribute one per entity
per cell.

The SQL emits `cohort_start` (a UTC date), `period_index` (zero-based),
`cohort_size`, and `returning_entities`, in cohort and period order.
Period zero includes returns later in the anchor period. Observed periods with
no returns have a count of zero. Periods starting at or after the observation
end are omitted, and the last observed period can be partial.

The shared Query IR schema and dispatcher still need to map retention inputs
to `RetentionQuery`, resolve registry references, and apply shared filters
through compiler-projected columns. This typed entry point uses the projected
event ID and built-in entity keys.

## Verification

Run from the repository root with the pinned Mesh toolchain and the
`clickhouse/clickhouse-server:26.3.72.6` image in the local Docker cache.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/retention/tests/verify.py
```

The fixture compares the compiled SQL and its bindings with the golden and
executes the generated SQL from a native Mesh binary. It uses the committed
ClickHouse migrations and the dashboard read role with a non-UTC session.
The fixture removes its Compose project and volume when it exits.
