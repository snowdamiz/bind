# Dashboard revisions migration gate

T5.4.1 stores the live dashboard and its history in PostgreSQL. The dashboard key is the project ID. [Migration](../../db/migrations/postgres/20261127001205_dashboard_revisions.up.sql)

## Storage contract

`bind_api` and `bind_worker` set the authorized project's `bind.project_id` locally in the transaction. Both roles can read `dashboards`, `dashboard_revisions`, and `dashboard_changelog` for that project. An absent dashboard row represents a project with no publications.

The current snapshot joins `dashboards` to `dashboard_revisions` on project ID and head revision. Each snapshot is a JSON object with a positive integer `spec_version`, a `pages` array, and an `items` array. Pages contain their sections and item references. Items retain their ownership, provenance, validation results, and other spec fields. The publish caller supplies the full document after validation. Readers can upgrade older spec versions in memory while the database retains the original snapshots. [Dashboard primitives and versioning](../plan/07-dashboard-primitives.md#versioning)

`dashboard_publish_revision` is the runtime write entry point. Its first two arguments are the project ID and expected head. Pass SQL `NULL` as the expected head for the first publish. Pass the new snapshot, actor kind, actor ID, trigger, summary, and change array in that order. The actor ID identifies the user, chat request, or agent run. Each change carries the operation, its affected spec IDs, and the reason. The final two arguments are the suggestion count and the revision being reverted. They default to zero and SQL `NULL`.

The function returns the new project-local revision number. It inserts the snapshot and one changelog entry and advances the head in the caller's transaction. At `READ COMMITTED`, SQLSTATE `55000` means the expected head is stale. Reload the current snapshot and revalidate the intended edit before retrying.

The changelog key `(project_id, revision)` also identifies the entry to revert. Its `base_revision` identifies the snapshot before that entry. For a revert, the caller uses the target entry and its snapshots to compute the inverse against the current head. Publish the resulting full snapshot with the current head as the expected head and the target as `p_reverts_revision`. The revert receives its own revision and changelog entry. [Dashboard agent ownership and changelog](../plan/08-dashboard-agent.md#user-edits-are-final-until-the-user-says-otherwise)

## Verification

```sh
python3 db/tests/migrations/dashboard_revisions/verify.py
```

The gate starts a disposable cluster with `PG_BINDIR` or the binaries reported by `pg_config --bindir`. It uses the deployment API and worker roles to test tenant isolation, concurrent publication, stale heads, rollback, snapshot versions, revert metadata, and project deletion. It also runs the paired down migration and republishes after reapply.

The gate passed on PostgreSQL 17.11 and the repository's pinned PostgreSQL 18.7 image.
