# Retention query compiler

`Kinds.Retention.Retention.compile_retention(project_id, visibility, journal, query)`
accepts a `RetentionQuery` with one cohort event, one return event, and
`periods_shown` from 1 to 10,000.

`Kinds.Retention.Retention.compile_retention_query(project_id, visibility, journal, fields, query)`
accepts a `RetentionQuerySpec` for the §7 Query IR with 1 to 52 periods.
Supply the authorized source event IDs and the fields resolved through the
query catalog for the same project. The caller resolves the entity to the
built-in actor or account column, or supplies a `CatalogEntity`.

The cohort selects one source event. Returns can select one or more source
events through `SelectedEvents`. Use `AnySourceEvent` for an omitted `return`
or one that supplies only `where`. The query's `filters` apply to both the
cohort and returns. `cohort_filters` and `return_filters` apply only to rows
in their respective selectors. A registry field in either selector must
belong to an event in that selector.

Both functions return a `ScopedRelation!String` with the SQL, project ID, and
bound parameters. Supply the current `EventVisibilitySnapshot` and
`EventDeletionJournal`. Execute under the read-only dashboard role with the
returned project ID as the ClickHouse tenant setting and quota key.

Periods are UTC hours, days, weeks, or months. Weeks start on Monday. The
observation window is `[read_window.from_ns, read_window.until_ns)`. The anchor
window starts at the same instant and ends at the exclusive `cohort_until_ns`
cutoff, which can equal the observation end.

Each nonempty entity key enters the cohort of its first visible anchor event in
the anchor window. A return requires a strictly later timestamp and can use the
same event type as the anchor. The compiler groups by entity key and calendar
period before counting returns, so repeated returns contribute one per entity
per cell.

The SQL emits `cohort_start`, `period_index` (zero-based), `cohort_size`, and
`returning_entities`, in cohort and period order. `cohort_start` is a UTC
timestamp for hourly periods and a date for calendar periods.
Period zero includes returns later in the anchor period. Observed periods with
no returns have a count of zero. Periods starting at or after the observation
end are omitted, and the last observed period can be partial.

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
