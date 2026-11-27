# Dashboard revision revert

Call `revert_dashboard_revision` from `Dashboard.Revisions.Revert` inside a
`READ COMMITTED` transaction with the authorized `bind.project_id` set locally.
Pass the project ID, the head revision shown to the caller, the target revision,
and the actor kind and ID. The validation callback receives the full JSON
snapshot and returns `Ok(())` to approve it. A validation error is returned to
the caller. The function returns the new revision number after publication.
[Dashboard revisions storage contract](../../../../docs/gates/dashboard-revisions.md)

The revert compares the target with its predecessor, then applies the inverse
to the current snapshot. The first publication has an empty predecessor. The
inverse keeps the live `spec_version`. It uses IDs for pages, sections, items,
and item references, and preserves independent additions to `user_modified`.
It compares object fields individually and arrays without stable identities
as whole values. Later edits that conflict with the inverse return
`dashboard_revert_conflict` with the affected path. An unavailable project or
target returns `dashboard_revert_not_found`. A stale head returns
`dashboard_revert_stale_head`, including when a concurrent publish wins during
validation.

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
