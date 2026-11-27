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

Add `services/api/dashboard/annotations` as an API dependency and register `GET /v1/projects/:project_id/annotations` with `ParserChangeAnnotations.handle_parser_changes`. Use `LogsAccess.logs_project_id` for the path parameter and delegate session and project authorization to `LogsAccess.authorize_logs_live`. The authorization callback returns the visible project's organization ID. The fixture shows the adapter. [Fixture registration](../../services/api/dashboard/annotations/tests/main.mpl)

Send `from` and `until` as RFC 3339 timestamps. The handler includes `from` and excludes `until`. The optional `event_types` parameter takes up to 32 comma-separated registry event type IDs. The response is `{ "annotations": [...], "truncated": false }`. It returns up to 250 parser changes ordered by timestamp, template ID, and version. `truncated` indicates additional matches. The registry template page currently displays template details, so `diffUrl` can be supplied when a diff view is available. [Parser change wire shape](../../web/src/dashboard/inspect/annotations.ts)
