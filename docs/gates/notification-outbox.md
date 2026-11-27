# T8.4 notification outbox storage gate

## Enqueue in the incident transaction

The caller uses the `bind_worker` role and sets `bind.org_id` and `bind.project_id` locally in each transaction. [Mesh adapter](../../services/worker/notifications/outbox/notification_outbox.mpl) · [PostgreSQL migration](../../db/migrations/postgres/20261127073500_notification_outbox.up.sql)

Call `enqueue_notification` on the borrowed connection that called `alert_observe_incident` and wrote the evaluator state. For an `applied` observation with disposition `firing`, `resolved`, or `renotify`, pass its incident ID, event sequence, and disposition. Enqueue one message per selected channel. The database checks the stored event and its disposition, so a silenced or grouped event cannot enqueue a notice of those kinds. Commit the state and notices together. If a required enqueue returns a status other than `enqueued` or `duplicate`, handle the failure before committing. [Incident observation contract](../../services/worker/alerts/incidents/README.md)

A message key is the lowercase SHA-256 hex digest of the UTF-8 PostgreSQL JSONB array text `[project_id, source_id, channel_id, kind, sequence]`. The incident ID is the source ID for an incident event. Use a stable UUID for a digest batch or test request and a positive sequence. Digest construction and test request validation belong to the caller. Reusing the same identity returns `duplicate` with the same key and preserves the original payload.

The caller supplies a stable project channel ID and one of `email`, `slack`, or `webhook`. The first enqueue records the transport for that channel ID. A subsequent enqueue with a different transport returns `channel_transport_conflict`. Resolve destinations through a project-scoped channel lookup. Use the same channel ID across Slack retries and webhook rotations for that destination. The outbox stores no destination URLs or credentials.

## Claim, authorize, and finish

The Mesh adapter runs each drain operation in a short scoped transaction. Commit each step before using its result in the next step. The epoch lock orders the deletion check with project tombstones. Each operation returns `scope_denied` for mismatched scope and `project_authority_changed` for a deleted project or missing deletion authority in a valid scope.

| PostgreSQL function | Contract |
| --- | --- |
| `notification_outbox_read(project, key)` | Returns state, attempt count, and next attempt time, or `not_found`. |
| `notification_outbox_claim(project)` | Claims one due row with `SKIP LOCKED`, increments its attempt count, and returns `claimed` with the key, channel ID, transport, attempt, lease token, and 30-second lease expiry. Returns `empty` if no row is claimable at that moment. |
| `notification_outbox_claim_email(project)` | Uses the same claim and recovery logic with the email transport filter applied before any row changes. |
| `notification_outbox_email_due(project)` | Reports whether an email row is due for a claim or expired-lease recovery in the given scope. It leaves the outbox rows untouched. |
| `notification_outbox_authorize(project, key, token)` | Returns `authorized` with the payload and source metadata when the token owns the current lease and more than 10 seconds remain. A repeated authorization returns `already_authorized`. A missing, expired, superseded, or too-short lease returns `stale_lease`. |
| `notification_outbox_finish(project, key, token, outcome, retry_after_seconds)` | Accepts `sent`, `retry`, or `dead`. A `sent` finish requires authorization. Retry or permanent failure can also record errors discovered before authorization. |

Issue at most one provider request per successful authorization. Authorize immediately before sending and keep the full request within the 10-second budget. The authorization is the last database check before the request. A deletion can commit after authorization, and the database cannot recall a request already issued.

Finish writes the row state and the receipt in one transaction. Replay the same key, token, outcome, and Retry-After value to recover the original receipt, even after a later attempt claims the row. A replay with different arguments returns `receipt_conflict`. A superseded or expired attempt with no saved receipt returns `stale_lease`.

The first attempt is due at enqueue. The seven retry delays are 5 seconds, 30 seconds, 2 minutes, 5 minutes, 15 minutes, 30 minutes, and 1 hour. The delay starts at the retry finish or at lease expiry if the process disappears. A permanent failure or exhausted retry goes `dead`. Claim also marks expired eighth attempts `dead` in batches of up to 32.

Slack reserves the project channel for the duration of the claim. After an authorized attempt records its result, the next claim for that channel waits at least one second. Pass a parsed, nonnegative Slack Retry-After delay in seconds with a `retry` finish. PostgreSQL applies the delay to the channel and uses the later of that delay and the retry schedule for the failed message. Other project channels remain claimable.

## Provider delivery and integration

Delivery across the provider boundary is at least once. If the provider accepts a request and the process dies before recording `sent`, a later attempt can send it again. Use the message key as `webhook-id` and as the email provider's idempotency key when supported. Slack incoming webhooks can deliver duplicates.

The metric publisher writes immediate notices in the same transaction as the incident and instance state. The scheduled evaluator still needs to call it with resolved channels. The trusted worker wakes the email drain from committed due work and minute cron. Slack and webhook delivery, dead-message admin notices, and channel health updates remain open. [Metric publication gate](alert-metric-store.md) · [Email drain gate](alert-email-drain.md)

## Run the gate

Run from the repository root with the compiler and runtime from the Mesh pin. The gate uses a disposable PostgreSQL cluster, a non-superuser migration owner, and independent native worker processes. It stops at send authorization and uses synthetic results for finish.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin services/worker/notifications/outbox/tests/verify.py
```

The gate passed on PostgreSQL 17.11 with Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. It covers migration rollback and reapply, observation rollback and replay, suppression, tenant isolation, concurrent claims, process death after committed authorization, retry offsets, stale leases, concurrent finish replay, Slack pacing, and deletion racing with authorization. [Executable gate](../../services/worker/notifications/outbox/tests/verify.py)
