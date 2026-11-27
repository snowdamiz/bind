# Dashboard save

`POST /v1/projects/:project_id/dashboard` accepts a snapshot and an expected
revision. Use the revision string from the dashboard GET response, or use
`null` for the first revision. Send the session cookie, the application's
`Origin` header, and `X-CSRF-Token` with the JSON request. Each item must appear
in one section of one page.

```json
{"expected_revision":null,"snapshot":{"spec_version":1,"pages":[],"items":[]}}
```

A successful save returns `200` with `{"revision":"1"}` for the first revision.
A stale head or a change in the registry or deletion journal during validation
returns `409`. The route uses the configured dashboard ClickHouse readers for
scalar, Series, and breakdown queries. Other query kinds return a validation error.

`DashboardSave.validate_dashboard_save` runs before the publication transaction
and adds the execution evidence to each ItemSpec. The route then rechecks the
session and project editor role, locks the validated registry and deletion
epochs, and computes changes from the expected revision. In that transaction,
`publish_dashboard_save` advances the head and writes the immutable revision
and changelog together. The GET response returns the editable ItemSpecs.
[Revision storage](../../../docs/gates/dashboard-revisions.md)

## Validation dependencies

- The Mesh save pipeline validates ItemSpecs against the generated T5.1.1
  schema before it loads the registry. The raw snapshot limit is 1 MiB.
  [Native shape check](../../../lib/query/schema/native/dashboard_shape.mpl)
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
MESHC=/path/to/pinned/meshc python3 -B services/api/dashboard_save/tests/verify.py
```

The gate runs the compiled Mesh save service and its native ItemSpec validator.
It reads the registry as `bind_api` in disposable PostgreSQL and
checks the revision tables after each rejection. The same field ID is retired
in one project and active in the other. Add `--clickhouse` to execute the scoped
Series SQL against the committed ClickHouse roles and retain its live metrics
in a revision. The live case passed on PostgreSQL 17.11 and ClickHouse
26.3.72.6. No Node process is needed for save validation.

Run the HTTP check to verify that changes to a session, membership, registry
field, or deletion journal during a live query prevent publication.

```sh
MESHC=/path/to/pinned/meshc python3 -B services/api/dashboard/tests/verify_saves.py
```
