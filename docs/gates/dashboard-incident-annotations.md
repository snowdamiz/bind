# Dashboard incident annotations

The native Mesh HTTP gate passed against PostgreSQL 17.11 on macOS arm64. The compiler and runtime came from Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture uses the existing session, project, and deletion authority with viewer sessions in two organizations. [Native gate](../../services/api/dashboard/annotations/tests/verify.py)

- The route includes incidents that opened before the query window and still overlap it. The gate excludes a resolution exactly at `from` and an opening exactly at `until`. Shifts of one nanosecond exercise both comparisons against PostgreSQL's microsecond timestamps.
- The opening rule version supplies the original name and event scope after a rule edit. The gate covers single-event, multi-event, built-in, and project-scoped queries. When a caller omits `event_types`, only project-wide incidents are eligible. The default source remains parser changes.
- The route returns deploys, parser changes, and incidents in one ordered response. The gate checks that a project tombstone blocks incident reads while the other tenant retains access to its own incident.
- The incident writer rejects a `test` observation and stores no incident for it. The current schema has no persisted test marker. The browser gate also verifies that an annotation tagged `isTest` stays off the chart. [Incident migration](../../db/migrations/postgres/20261127071729_alert_incidents.up.sql)

Chromium and WebKit passed all 46 checks in the saved-dashboard and inspect suites. The incident case verifies exact request bounds, SVG span placement for a resolved incident and an ongoing incident, deploy and parser markers, and surviving series values after an annotation HTTP 503. The chart clips spans to the resolved read window at millisecond rendering precision. Both browsers verified that incident names link to the corresponding incident in the current project. [Browser gate](../../web/e2e/dashboard-live.spec.ts)

The integrated branch passed 104 Chromium and WebKit checks. The assembled API gate on PostgreSQL 17.11 and ClickHouse 26.3.72.6 returned all three sources together, including a real incident opened before the query window. [Assembled API gate](../../services/api/dashboard/tests/verify_saves.py)

## Run the gates

Set `MESHC` and `MESH_RT_LIB_PATH` to the pinned compiler and runtime. Set `PG_BINDIR` to the PostgreSQL bin directory. The native gate starts and stops its own PostgreSQL cluster and HTTP server.

```sh
python3 -B services/api/dashboard/annotations/tests/verify.py
```

From `web/`, run the repository Playwright workflow.

```sh
npm run test:e2e -- dashboard-live.spec.ts dashboard-inspect.spec.ts
```
