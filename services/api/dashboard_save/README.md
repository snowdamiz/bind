# Dashboard save

`DashboardSave.save_dashboard` accepts a complete candidate snapshot with raw
ItemSpecs. When composing an edit from a stored revision, extract each ItemSpec
without its `validation` member. The save function regenerates that member
from the query results. Each item must appear in one section of one page.

Call the function after authorizing the actor to edit the project. Pass the
expected head, the trusted actor and changelog, a UTC clock in nanoseconds,
and the refresh policy. The function starts a project-scoped Postgres
transaction after validation succeeds. The T5.4.1 publication function advances
the head and writes the snapshot and changelog together. A stale head returns
`dashboard_save_stale_head`. [Revision storage](../../../docs/gates/dashboard-revisions.md)

## Validation dependencies

- Use `createDashboardShapeCheck` for `check_shape`. It validates the encoded
  array of raw ItemSpecs with the T5.1.1 schemas. Map its null result to success
  and its error message to rejection. [Schema adapter](../../../lib/query/schema/scripts/dashboard-save.mjs)
- Load one registry for the authorized project. Include retired fields so
  validation can explain their rejection. Return live entity IDs and event
  bindings keyed by role. The compiler receives the same registry.
- Compile each Query IR using the scoped query dispatcher. Report the earliest
  event read, including the previous period or cohort lookback. Use `None` for
  hot-only relations. A read older than 60 days selects the 15-second profile.
- Execute the compiled SQL with its bound parameters using the matching
  dashboard ClickHouse profile. Enforce the supplied timeout and both row
  limits while the query runs. Return the measured duration, rows read, all
  result rows, and health evidence for the complete display result.

All references pass before compilation starts. All queries compile before any
execute. Query-backed items store the SQL, bound parameters, result row count,
duration, rows read, and up to ten sample rows per query. Note bindings follow
the same checks as primary queries.

The display limits are 1 group for a metric tile, 24 for a time series, 12 for
a funnel, 500 for an entity list, and 400 cells for a heatmap. A bar uses its configured limit, or 50,
plus a group when the configuration enables the other bucket. The page refresh
budget uses the sum of measured query durations per page. An over-budget agent
save fails. A user or chat save increases the interval by the smallest whole
multiple that fits the measured cost. User and chat saves also record warnings
for empty results, all-zero results, and excess groups.

## Run the save gate

```sh
npm --prefix lib/query/schema ci --ignore-scripts
MESHC=/path/to/pinned/meshc python3 services/api/dashboard_save/tests/verify.py
```

The gate runs the compiled Mesh save function and the real ItemSpec schema
validator. It reads the registry as `bind_api` in disposable PostgreSQL and
checks the revision tables after each rejection. The same field ID is retired
in one project and active in the other. Add `--clickhouse` to execute the scoped
Series SQL against the committed ClickHouse roles and retain its live metrics
in a revision. The live case uses the repository's pinned Docker image.
