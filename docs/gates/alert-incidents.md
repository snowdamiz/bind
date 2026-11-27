# T8.3 incident storage and API gate

## Browser API

Routes are under `/v1/projects/:project_id/alerts`. A visible project member can read them. Acknowledgement and window writes require a project editor, the app origin, a current session and its CSRF token.

| Request | Result |
| --- | --- |
| `GET /incidents` | Lists up to 100 incidents in reverse opening order. Use `?before=<next_before>` for the next page. Filters accept `rule_id`, `state` (`open` or `resolved`), `severity`, `service`, and RFC 3339 `from` and `until` on opening time. |
| `GET /incidents/:id` | Returns the incident, its opening rule version, current acknowledgement, and instance list. |
| `GET /incidents/:id/events` | Lists up to 100 events in sequence order. Use `?after=<next_after>` for the next page. |
| `POST /incidents/:id/acknowledge` | Accepts `{"expected_flaps":0}` for the first firing cycle. Use the incident's current `flaps` value. A retry in that cycle returns the original acknowledgement. |
| `POST /rules/:id/test-fire` | Accepts a decimal-string `expected_version` and a client-generated UUID `request_id`. Returns the same `incident_id` for retries of that request. |
| `GET /silences` and `GET /maintenance-windows` | List the project's windows of that kind. |
| `POST /silences` | Creates a window with `matcher`, `starts_at`, `ends_at`, and a nonblank `reason`. Timestamps use RFC 3339 with an offset or `Z`. |
| `POST /maintenance-windows` | Creates a weekly window with `matcher`, ISO `weekday` (Monday=1), local `start_time` (`HH:MM`), elapsed `duration_minutes` (1–10080), and an IANA `time_zone` or `UTC`. |
| `DELETE /silences/:id` and `DELETE /maintenance-windows/:id` | Remove a window. Stored events retain the matched window ID. |

A matcher contains exactly one of `{"rule_ids":["alr_Example"]}` or `{"labels":{"env":"production","service":"checkout"}}`. Rule IDs match any listed rule. Label matchers require every supplied label to match the observation. Supported keys are `env`, `service`, and `event_type`. Windows include the start and exclude the end.

Weekly windows start on the scheduled date in the named time zone. A skipped local start moves forward by the DST gap. An ambiguous local start uses the second occurrence. The duration counts elapsed minutes, including when the window crosses midnight or an offset change.

Test firing leaves the live incident and evaluator state alone. History marks the test with `is_test: true` and shows the resolution at five minutes. The transaction writes an audit entry and one `test` outbox message per eligible rule channel or severity default. The fixture verified owner fallback, one receipt under concurrent retries, bounded history, and chart exclusion. It issued zero provider requests. [Test incident migration](../../db/migrations/postgres/20261127075500_alert_test_incidents.up.sql)

## Run the gate

Run from the repository root with the pinned Mesh compiler and matching runtime. The gate starts PostgreSQL and the native API with temporary files and loopback ports. It seeds a browser session directly. A fixture queue verifies the worker disposition in the same transaction as the incident write.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin services/api/alerts/incidents/tests/verify.py
```

The gate passed on PostgreSQL 17.11 with Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. It builds the assembled API and exercises its registered incident and window routes. It covers two tenants, concurrent grouping and replay, rule version fences, exact numeric event history, rollback, acknowledgement, flap recovery, weekly boundaries, retention, and project deletion. Active silence and maintenance cases leave incident events and produce zero fixture queue entries. [Executable gate](../../services/api/alerts/incidents/tests/verify.py) · [Worker SQL contract](../../services/worker/alerts/incidents/README.md)

## Built web app

Chromium and WebKit passed the create-rule, test-fire, and history flow against the native API, PostgreSQL 17.11, and ClickHouse 26.3.72.6. The browser opens the test incident, reads its timeline, filters history by state and rule, and returns to the filtered list from detail. PostgreSQL recorded two test incidents and two eligible email outbox messages across the two browser runs, with zero live incidents. Provider delivery was outside this fixture. [Browser gate](../../web/fixture/alert-test-fire.live.spec.ts)

Run with the web dependencies and both Playwright browsers installed.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin python3 -B services/api/alerts/tests/verify.py --browser
```
