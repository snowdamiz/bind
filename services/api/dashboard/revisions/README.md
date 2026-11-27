# Dashboard revision revert

`POST /v1/projects/:project_id/dashboard/changelog/:revision/revert` reverts a
changelog entry. The path contains the target revision. Send the current head
from the dashboard GET response as `{"expected_revision":"5"}`, with the same
session cookie, origin, and CSRF token as a dashboard save. The response contains
the new revision as a decimal string, for example `{"revision":"6"}`.

`GET /v1/projects/:project_id/dashboard/changelog` returns the current
`head_revision` and the caller's `can_revert` permission with each page.
The head stays current even when the `before` cursor loads older entries.
The web changelog uses the head it displayed when the caller opened the
confirmation dialog.

The API validates the restored snapshot against current registry references and
the live query readers. It regenerates stored query evidence before publication.
The publication transaction checks the session, editor role, registry and
deletion epochs, and expected head. It writes the new revision, changelog, and
`dashboard.revert` audit entry together.
[Dashboard revisions storage contract](../../../../docs/gates/dashboard-revisions.md)

The revert compares the target with its predecessor, then applies the inverse
to the current snapshot. The first publication has an empty predecessor. The
inverse keeps the live `spec_version`. It uses IDs for pages, sections, items,
and item references, and preserves independent additions to `user_modified`.
It compares object fields individually and arrays without stable identities
as whole values. The inverse compares editable item fields and discards old
query evidence. Later edits that conflict with the inverse return
`dashboard_revert_conflict` with the affected path. An unavailable project or
target returns `dashboard_revert_not_found`. A stale head returns
`dashboard_revert_stale_head`, including when a concurrent publish wins during
validation.

For callers that already hold an authorized transaction, the
`revert_dashboard_revision` validation callback returns the validated snapshot.
The HTTP handler calls `prepare_dashboard_revert` first, then
`publish_user_dashboard_revert` in a later transaction.

## Agent signal

The new changelog entry has `trigger = 'revert'` and `reverts_revision` set to
the target. A project-scoped worker can read the original agent run and its
changes by joining the two entries. The target snapshot remains available at
`(target.project_id, target.revision)` for item provenance. T6.6 can use these
rows to build suppression records for candidate additions and renames.

```sql
SELECT undo.revision AS signal_revision, target.revision AS target_revision,
       target.actor_id AS agent_run, target.changes
FROM public.dashboard_changelog undo
JOIN public.dashboard_changelog target
  ON (target.project_id, target.revision) = (undo.project_id, undo.reverts_revision)
WHERE undo.trigger = 'revert' AND target.actor_kind = 'agent'
ORDER BY undo.revision;
```

## Verification

```sh
MESHC=/path/to/pinned/meshc python3 services/api/dashboard/revisions/tests/verify.py
```

The test starts disposable PostgreSQL, applies the T5.4.1 migration and its
prerequisites, runs the Mesh entry point as `bind_api`, and reads the agent
signal as `bind_worker`.

Run the assembled API gate to verify live query validation, conflict responses,
and rollback when the audit write fails.

```sh
MESHC=/path/to/pinned/meshc python3 -B services/api/dashboard/tests/verify_saves.py
```
