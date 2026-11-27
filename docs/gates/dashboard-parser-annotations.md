# Dashboard deploy and parser annotations

The standalone Mesh handler passed against PostgreSQL 17.11 on macOS arm64 using the pinned Mesh 0.1.8 toolchain. The gate ran the registry publisher as `bind_worker` and made HTTP requests to the handler as two viewers. [Gate source](../../services/api/dashboard/annotations/tests/verify.py)

- New versions appeared at their recorded PostgreSQL timestamps. Exact replay preserved the snapshot receipt, timestamp, and annotation ID. A failed receipt rolled back the publication timestamp.
- Migration replay and reversal preserved existing snapshot bundles. A legacy publication with an unknown timestamp and a stored draft both stayed off the chart. Removing live membership preserved the timed publication in chart history.
- Each viewer saw only their own project's rows. The gate covered event type filtering, inclusive start and exclusive end, a nanosecond boundary, equal-time ordering, the 250-row cap, and project deletion.
- Deploy-only and combined reads returned the selected sources in timestamp order. Event type filters scoped parser changes and left project-wide deploy markers visible.

Run the gate with `MESHC` set to the pinned compiler and `PG_BINDIR` set to the directory containing the PostgreSQL binaries.

```sh
python3 -B services/api/dashboard/annotations/tests/verify.py
```

The gate starts a temporary PostgreSQL cluster and sends HTTP requests over loopback. It exercises the Mesh-only balanced JSON parser path through `publish_draft`. The gate removes its temporary directory and stops both processes on exit.

## Activation

Apply `20261127065424_registry_parser_publication_time` and `20261127072500_deploy_release_observation` before deploying the annotations handler. New parser versions get a `published_at` value in the transaction that publishes their snapshot and live receipt. Older versions keep their stored creation times and snapshot receipts. Their publication time stays unknown. The loader records new releases at successful settlement. [Loader publication gate](deploy-release-observation.md)

The assembled API registers `GET /v1/projects/:project_id/annotations` and uses the existing session and project authority. The dashboard API gate verified that deploys and parser publications appeared together at exact timestamps, and that it rejected a foreign project, on PostgreSQL 17.11 and ClickHouse 26.3.72.6. [Assembled API gate](../../services/api/dashboard/tests/verify_saves.py)

Send `from` and `until` as RFC 3339 timestamps. The handler includes `from` and excludes `until`. Set `sources` to `deploys`, `parser_changes`, or both separated by a comma. Omitting it selects parser changes. The optional `event_types` parameter takes up to 32 comma-separated registry event type IDs. The response is `{ "annotations": [...], "truncated": false }`. It contains up to 250 total matches ordered by timestamp, source, and stable identity. `truncated` indicates additional matches. [Annotation wire shapes](../../web/src/api/dashboard-annotations.ts)

Saved time-series charts request their configured sources for the resolved query window. They deduplicate deploys with known equal service and commit within ten minutes, cap plotted annotations at 50, and count remaining results. Chromium and WebKit verified exact request bounds, parser event filtering, marker and commit-link rendering, and continued chart data when annotations return 503. The combined browser run passed 102 tests. [Browser gate](../../web/e2e/dashboard-live.spec.ts)
