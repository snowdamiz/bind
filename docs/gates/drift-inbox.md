# T9.2 drift inbox read API

## Route registration

Import `register_drift_inbox_routes` from `Drift.Route` and compose it with the browser router using `|> register_drift_inbox_routes(config.pool, config.app_origin)`. The pool uses `bind_api`. Apply the drift inbox migration before registering the routes. The native gate mounts the routes in a disposable listener while production listener integration is pending.

The routes use the `__Host-bind_session` cookie and the existing browser project visibility rules. A project with `org` access is visible to its organization members, including viewers. A project with `restricted` access is visible to owners and admins. Each response uses `Cache-Control: no-store` and `Vary: Origin`. An explicit `Origin` must match the configured app origin.

## Wire contract

Each path starts with `/v1/projects/{project_id}/drift`.

| Method | Path suffix | Query | Success body |
| --- | --- | --- | --- |
| `GET` | None | `before` | `{ "reports": [summary, ...], "next_before": string or null }` |
| `GET` | `/repos/{repo_id}/pulls/{pull_number}/reports` | `before` | `{ "reports": [summary, ...], "next_before": string or null }` |
| `GET` | `/repos/{repo_id}/pulls/{pull_number}/reports/{report_id}` | `after_finding` | `{ "report": detail, "findings": [finding, ...], "next_after_finding": string or null }` |

`project_id` uses the existing positive UInt32 range. `repo_id`, `pull_number`, `report_id`, and `before` are positive signed PostgreSQL `bigint` values. Send them as canonical decimal text. Keep all IDs and cursors as strings in the client. The detail key is the complete project, repository, pull, and report tuple.

The inbox and history return up to 25 summaries in descending numeric `report_id` order. Pass `next_before` as the exclusive `before` boundary, or omit it for the first page. Each request rechecks live eligibility. Refresh from the first page to pick up new selections. A change in the selected report can move a pull within the inbox while a client pages.

| Summary field | Value |
| --- | --- |
| `report_id`, `repo_id`, `pull_number` | Canonical decimal strings. |
| `head_sha`, `base_sha` | The analyzed head and base tip SHAs. |
| `published_at` | The report's original publication timestamp in UTC with microseconds. |
| `finding_count` | JSON integer. Zero represents a published report with an empty finding list. |
| `is_current` | Boolean. True means the report is selected and matches the latest durable admission for head, base, and deletion epoch. |

Detail adds `merge_base_sha`, which can be null for an empty report. Findings use the report's stored order and return up to 20 per page. Omit `after_finding` on the first page or send `0`. Use `next_after_finding` as the exclusive ordinal boundary for the next page. The ordinal is a canonical decimal string in the positive PostgreSQL integer range. The pair `(report_id, ordinal)` identifies the finding within its scoped report.

| Finding field | Value |
| --- | --- |
| `ordinal` | One-based position in the stored report. |
| `kind` | `callsite_added`, `reworded`, `field_added`, `field_changed`, `field_removed`, `callsite_removed`, `severity_changed`, `became_dynamic`, or `pii_added`. |
| `level` | `info`, `warning`, or `breaking`, as stored by the classifier. |
| `base_site_id`, `head_site_id`, `template_id` | Nullable unsigned 64-bit decimal strings. |
| `base_hole`, `head_hole` | Nullable nonnegative signed 64-bit decimal strings. |
| `event_type_id`, `field_id`, `registry_ids_omitted` | Registry IDs at analysis time. A missing ID is null. An ID longer than 128 bytes becomes null and sets `registry_ids_omitted` to true. |
| `pii_class` | The stored PII classification for `pii_added`, or null. |
| `item_ids`, `alert_rule_ids`, `item_count`, `alert_rule_count` | Analysis-time reference IDs and their full counts. Each ID array contains up to 25 stored entries. Null arrays and counts mean unresolved impact. Empty arrays and zero counts mean the lookup resolved with no references. |

Errors use `{ "error": { "code": string, "message": string, "fix": string } }`.

| Status | Codes |
| --- | --- |
| `400` | `invalid_drift_cursor` |
| `401` | `unauthenticated` |
| `403` | `origin_mismatch` |
| `404` | `project_not_found`, `drift_report_not_found` |
| `503` | `drift_inbox_unavailable` |

A visible project with active deletion authority can have an empty inbox. History returns `404` if the pull has no eligible reports. The history and detail routes also return `404` when the report's project, repository, or deletion authority is unavailable.

## Publication and integration limits

The inbox includes the selected report only while its head and base match the latest durable admission. A replacement admission hides the old report from the inbox until a matching publication exists. History and detail can still return that report with `is_current: false` while the project and repository link remain active and the report's deletion epoch matches the journal. A pending deletion, a project tombstone, or a missing journal blocks reads. Unlink removes reports for the project and repository. [Drift report store](drift-report-store.md)

Section 11 describes drift as static analysis of a pull revision. The read API exposes that analysis and its recorded impact. `is_current` describes the durable Bind observation. Live GitHub lifecycle and repository display names require a separate authority. Keep acknowledgement, dismissal, notification state, and webhook admission outside this contract until their owning integrations provide durable facts. [GitHub App plan](../plan/11-github-app.md)

## Native gate

Run from the repository root with the pinned Mesh compiler and local PostgreSQL binaries.

```sh
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgresql/bin \
  python3 services/api/drift/tests/verify.py
```

The gate builds a conditional HTTP listener and the T9.1 Mesh writer fixture, seeds hashed browser sessions, and runs both against disposable PostgreSQL. It checks the HTTP response fields, headers, pagination, and size, plus the database grants and rollback.

Passed on macOS arm64 with PostgreSQL 17.11 and Mesh built at `61f423a8a32eff8ab929df84c10411b17e5ff088`.

```text
PASS scoped browser sessions, overlapping bigint pull identities, classifier facts, unknown and zero impact
PASS stale head and base exclusion, historical detail and prior-basis replay, bounded finding projection
PASS stable, exact keyset pagination for inbox and report history
PASS deletion epoch, unlink and relink, pending deletion, and tombstone isolation
PASS conditional composition, API-only grants, generic HTTP errors, and report-preserving rollback
```

## Browser gate

Run from `web/` with the locked dependencies, Playwright Chromium and WebKit, and OpenSSL.

```sh
npm run typecheck
npm run test
npx playwright test -c fixture/drift-inbox.playwright.config.ts
```

The Playwright gate builds the production Vite app in a temporary directory and serves it over local HTTPS. The fixture checks the browser session cookie and serves synthetic responses that match the wire contract. The cases cover the following behavior.

- Keyboard navigation through the project sidebar, inbox, report history and detail, with exact signed-bigint IDs and independent inbox and history cursors.
- Current and superseded states driven by `is_current`, exact analysis-time IDs, resolved-zero and unknown impact, and bounded finding and reference samples.
- Loading, retry, empty inbox and empty report, revoked data, expired sessions, invalid cursors, mismatched report scope, and cancellation during a project switch.
- WCAG A and AA and best-practice axe checks in light and dark themes, with narrow viewport checks on report detail. Screenshots go to `web/test-results/drift-inbox/` by default.

On macOS arm64, 12 browser cases and 186 web unit tests passed. Production requires the drift migration and route registration on the browser listener. The full T9.2 gate also requires Slack notification delivery. The browser shows that repository names, GitHub links, acknowledgement, deployment status, and notifications are unavailable.
