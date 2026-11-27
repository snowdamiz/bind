# Dashboard parser annotations

The standalone Mesh handler passed against PostgreSQL 17.11 on macOS arm64 using the pinned Mesh 0.1.8 toolchain. The gate ran the registry publisher as `bind_worker` and made HTTP requests to the handler as two viewers. [Gate source](../../services/api/dashboard/annotations/tests/verify.py)

- New versions appeared at their recorded PostgreSQL timestamps. Exact replay preserved the snapshot receipt, timestamp, and annotation ID. A failed receipt rolled back the publication timestamp.
- Migration replay and reversal preserved existing snapshot bundles. A legacy publication with an unknown timestamp and a stored draft both stayed off the chart. Removing live membership preserved the timed publication in chart history.
- Each viewer saw only their own project's rows. The gate covered event type filtering, inclusive start and exclusive end, a nanosecond boundary, equal-time ordering, the 250-row cap, and project deletion.

Run the gate with `MESHC` set to the pinned compiler and `PG_BINDIR` set to the directory containing the PostgreSQL binaries.

```sh
python3 -B services/api/dashboard/annotations/tests/verify.py
```

The gate starts a temporary PostgreSQL cluster and sends HTTP requests over loopback. It exercises the Mesh-only balanced JSON parser path through `publish_draft`. The gate removes its temporary directory and stops both processes on exit.

## Activation

Apply `20261127065424_registry_parser_publication_time` before running the updated registry publisher or handler. New parser versions get a `published_at` value in the transaction that publishes their snapshot and live receipt. Older versions keep their stored creation times and snapshot receipts. Their publication time stays unknown.

The assembled API registers `GET /v1/projects/:project_id/annotations` and uses the existing session and project authority. The dashboard API gate verified the authenticated route, exact publication time, and foreign-project refusal on PostgreSQL 17.11 and ClickHouse 26.3.72.6. [Assembled API gate](../../services/api/dashboard/tests/verify_saves.py)

Send `from` and `until` as RFC 3339 timestamps. The handler includes `from` and excludes `until`. The optional `event_types` parameter takes up to 32 comma-separated registry event type IDs. The response is `{ "annotations": [...], "truncated": false }`. It returns up to 250 parser changes ordered by timestamp, template ID, and version. `truncated` indicates additional matches. The registry template page currently displays template details, so `diffUrl` can be supplied when a diff view is available. [Parser change wire shape](../../web/src/dashboard/inspect/annotations.ts)

Saved time-series charts with `parser_changes` enabled request annotations for their resolved time window and event types. They cap plotted changes at 50 and count the remaining results. Chromium and WebKit verified exact nanosecond request bounds, the publication marker, removal of stale annotations after a range change, and continued rendering of chart data when annotations return 503. [Browser gate](../../web/e2e/dashboard-live.spec.ts)
