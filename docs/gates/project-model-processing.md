# Project model-processing authority

T10.6, the project-level model stop in T10.8, and the model-call guard in §14 share the project setting enforced by Postgres. An active project without a settings row resolves to `enabled = true, revision = 0`. The guard, provider allowlist, configured budgets and breakers still have to permit each call.

## API integration contract

Run these functions on the `bind_api` connection. Within the transaction, set `bind.org_id`, `bind.project_id` and `bind.user_id` with transaction-local `set_config` calls. Use the server-resolved org and project and the authenticated session's user ID. Apply the normal project authorization and session checks before calling. The database checks the scoped project, live membership and active deletion state.

```sql
SELECT enabled, revision
FROM public.project_model_processing_read($1::bigint);

SELECT outcome, enabled, revision
FROM public.project_model_processing_set($1::bigint, $2::bigint, $3::boolean, $4::inet, $5::text);
```

- Read returns one row for a visible active project and zero rows for an inaccessible or inactive project. Organization-access projects are visible to all four organization roles. At this base, restricted projects are visible to owners and admins.
- Set takes the project ID, expected revision and desired enabled flag. The optional IP address and user agent are audit context. At `READ COMMITTED`, an owner or admin receives `updated` with the next revision, `unchanged` with the current revision if the desired value already holds at the expected revision, or `conflict` with the current state if the expected revision is stale. An inaccessible or inactive project raises SQLSTATE `42501`. A null or negative expected revision or a null setting raises `22023`. Report success after commit.
- A change appends `project.model_processing.update` to the org audit chain in the same transaction. The current user is the actor. Metadata includes the previous and new enabled flags and the revision. A no-op, conflict, or rolled-back transaction leaves no audit entry for the requested change.

Use the existing metering pool with `bind_worker` execute privileges and the server-resolved project ID in `LlmAttemptKey`. Use `LlmTransport.complete_chat_before` or `complete_chat` for chat and `complete_model` or `complete_model_text` for background. The transport handles a database denial as `MeteringDenied(ProjectProcessingDisabled)`. A cached `GuardPolicy` can still block a call earlier. A cached policy that allows processing cannot override the database.

## Commit and retry semantics

A positive reservation takes a shared lock on the existing project deletion epoch row before the global meter locks. The setter takes a conflicting lock on that row even when the setting has never been written. A reservation waiting behind a committed switch-off sees the new state at `READ COMMITTED`. It returns `project_processing_disabled` without a permit or spend row. Missing deletion authority, a project tombstone, or a legacy deleted loader state also denies new positive reservations.

A reservation committed before the switch-off may still dispatch once within its existing permit window of at most 30 seconds. A dispatched request may finish and settle. The switch does not revoke permits or cancel network requests. Matching attempts already recorded remain duplicates and mismatched replays still fail. A blocked new attempt has no row and the same key can be retried after re-enable. Zero-cost guard-rejection recording, finalization, budgets, breakers, and the existing reservation grants retain their prior behavior.

The down migration restores the previous reservation function and removes the setting and its functions. Existing metering and audit history survive. Reapplying starts active projects at the compatibility default again.

## Local verification

Set `MESHC_BIN` to the Bind-pinned Mesh compiler and `PG_BINDIR` to the PostgreSQL bin directory. Run from the Bind checkout.

```sh
python3 lib/llm/metering/tests/verify_project_processing.py
python3 lib/llm/metering/tests/verify.py
python3 lib/llm/transport/tests/verify.py
```

Passed on Apple Silicon with PostgreSQL 17.11 and Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`.

- Distinct PostgreSQL sessions waited on both switch-off races and received a denial after commit. The reverse order admitted one reservation and allowed settlement after switch-off. Concurrent writers at the same revision produced one update, one conflict and one audit entry. The SQL gate also covered tenant and role checks, project deletion, and exact rollback of the prior function definition and ACL.
- The pinned native transport opened zero HTTP connections and created zero spend rows in either lane for the disabled project with stale allow policies. Enabled requests reached the synthetic loopback once each for both lanes on an independent project, after transaction rollback, and on retry after re-enable. Replaying a previously admitted attempt opened zero new connections.
- The existing metering and transport suites covered guard records, budgets, breakers, provider reply and retry handling. The authority gate also reran budget, tier and breaker checks with the migration applied. The gates used disposable local PostgreSQL and synthetic provider data.
