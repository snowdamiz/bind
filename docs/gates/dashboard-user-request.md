# T6.7 dashboard requests from the browser

`POST /v1/projects/:project_id/dashboards/runs` accepts a JSON object containing
only `request_id`. Use a lowercase, hyphenated, nonzero UUID. Keep the same UUID
when retrying one request. The JSON body limit is 256 characters. Send the
existing session cookie, the exact app `Origin`, `Content-Type: application/json`,
and `X-CSRF-Token` from `/v1/session`.
The API takes the requester from the session. Owners and admins can request
suggestions for visible projects. Members can request them for organization-visible
projects. Viewers cannot request them.

A new admission returns `202`. Exact replay by the same authorized requester
returns `200` with the current receipt for that run.

```json
{
  "admission": "admitted",
  "run_id": "b1c464ac-4dc3-45cb-8892-fd83a21de760",
  "run_status": "active",
  "dispatch": "pending",
  "arrange_job_id": null,
  "cutoff_ns": "1795791600000000000",
  "base_revision": "12",
  "suggested": null
}
```

`admission` is `admitted` or `replay`. The run ID equals `request_id`. The
cutoff and base revision are fixed at admission. `base_revision` is `null`
when the project has no head. `run_status` is `active` or a durable terminal
status such as `finished`, `abandoned`, `expired`, `stale_revision`, or
`deletion_changed`. `suggested` is the number of offers staged by publication,
including zero for a finished run with no offers. The existing
`GET /v1/projects/:project_id/dashboard/suggestions` shows reviewable offers.

`dispatch: pending` means the request is durable and still awaits its assigned
trusted worker. `dispatch: enqueued` includes the UUID of the committed Arrange
job and records the handoff. `dispatch: not_enqueued` means the run ended before
that handoff. Use the same POST to retrieve the run status and receipt. If Jobs
exhausts its attempts, an operator can redrive the existing job while the run
is active. An active run expires 24 hours after admission.

| Status | Error code | Meaning |
| --- | --- | --- |
| 400 | `invalid_dashboard_run_request` | The request body or UUID is invalid. |
| 401 | `unauthenticated` | The session is missing or expired. |
| 403 | `origin_mismatch`, `csrf_mismatch`, `dashboard_edit_denied` | The browser check or editor authorization failed. |
| 404 | `project_not_found` | The project ID is invalid or the project is outside the session's visibility. |
| 409 | `dashboard_run_active` | Another run is active in the project. Retry this UUID after the active run ends. |
| 409 | `dashboard_run_request_conflict` | The UUID already belongs to a different requester or trigger in this project. |
| 409 | `dashboard_run_deletion_changed` | Deletion authority prevents admission or replay. |
| 415 | `json_required` | The content type must be JSON. |
| 429 | `dashboard_run_quota` | The project has six manual admissions in the rolling hour. Failed runs count. Exact replay uses no additional slots. |
| 503 | `dashboard_run_unavailable` | The API could not confirm the admission. Retry the same UUID. |

Manual requests use suggestion mode with autoplay `automatic`, `suggest_only`,
or `off`. When model processing is disabled or the project has opted out, the
worker uses the deterministic planner. It can offer a blank-slate layout and
returns zero offers for a populated dashboard. The dashboard head changes only
when a user accepts a suggestion or makes another dashboard edit.

## Trusted handoff

The admitted `dashboard_runs` row is the handoff record. The scoped API SQL
entry point accepts only this trigger. The API role has no Jobs table or
dispatch function access. The trusted worker polls one pending run per assigned
organization and project per pass. When a candidate exists, it takes the run
admission lock, then commits `Jobs.enqueue_in` and the Arrange receipt in one
transaction. A failed enqueue or commit leaves the run pending for the next
pass or restart. Replicas reuse the same Jobs request key. Without a matching
placement, the run stays pending until a matching worker picks it up or the run
expires. Configure placements according to the production Jobs gate.
[Jobs gate](dashboard-run-jobs.md)

## Route registration and local gate

Import `register_dashboard_run_routes` from `Dashboard.RunRoute` and add
`|> register_dashboard_run_routes(config.pool, config.app_origin)` to the API
router. The local gate compiles a disposable copy of the assembled API with
that registration and builds the production worker at the Bind Mesh pin.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  BIND_MESH_SOURCE=/path/to/pinned/mesh \
  python3 -B services/worker/dashboard/jobs/tests/verify_user_request.py
```

[Gate fixture](../../services/worker/dashboard/jobs/tests/verify_user_request.py)

Passed on macOS arm64 with Mesh `61f423a8`, PostgreSQL 18.7, and ClickHouse
26.3.72.6. The gate applied, rolled back, and reapplied the migration, used real API
sessions, and verified editor scope, concurrent admission, the rolling limit,
and actor-bound replay. A deferred enqueue failure left the request pending.
Two restarted workers sharing the correct placement produced one Arrange job
and one fill and publication job per run. The off project exposed an acceptable
suggestion in the HTTP inbox while its head stayed empty. The populated head
remained at revision 1. The gate recorded zero provider connections and meter
rows. A deletion epoch change removed the stale offer and its count from replay.

The durable run regression gate also passed on PostgreSQL 17.11 at the same
Mesh pin. [Durable run gate](dashboard-runs.md#native-gate)
