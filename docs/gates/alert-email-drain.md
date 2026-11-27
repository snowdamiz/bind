# T8.4 alert email drain

## Call the drain

Import `AlertEmailConfig` and `drain_alert_email` from `AlertEmailDrain` in the `bind-alert-email-drain` Mesh package. Call `drain_alert_email(pool, project, config)` with a `bind_worker` pool, a `NotificationProject`, and deployment-owned configuration. The configuration contains the existing `Postmark` client settings and the HTTPS app origin. Apply the migration before calling the drain. [Mesh entry point](../../services/worker/notifications/drain/alert_email_drain.mpl) · [Migration](../../db/migrations/postgres/20261127081000_alert_email_drain.up.sql)

Each call claims at most one due row. A completed attempt returns `message_key`, a fixed `reason`, and the outbox `receipt`. The receipt gives the resulting state, attempt number, and next attempt time. An empty queue or a lost project or lease fence returns a status. A database error returns a fixed error and leaves any unfinished lease to the outbox recovery schedule. [Outbox contract](notification-outbox.md#claim-authorize-and-finish)

The standalone drain records unsupported transports and message kinds as permanent failures. Use a transport dispatcher when the project has active transports beyond email. Scheduler registration, worker configuration, drain wake-ups after publication, and the web destinations for the email links remain integration work.

## Message and delivery behavior

The drain builds firing, repeat, and recovery email from the exact incident event and the rule version recorded on that event. It uses the separate test incident receipt for `test` and checks the stored test marker, sequence, incident ID, and rule version. Test messages include a `[test]` subject prefix and a Postmark `test` tag.

The bounded Mesh renderer follows the T8.7 plain-text format for subjects, summaries, and links. It uses safe display names, typed values and times, and links built from the configured app origin and project identifiers. It omits instance labels, log bodies, sample rows, and mutable peak values. The provider endpoint requires HTTPS with a loopback HTTP exception for local tests. [Firing template](../../templates/email/alert_firing.txt) · [Recovery template](../../templates/email/alert_resolved.txt)

The preparation query resolves the current recipient. At the send boundary, PostgreSQL authorizes the lease and checks the recipient again in the same transaction. A missing or revoked channel ends the attempt, and a change to another eligible address schedules a retry. A committed project tombstone blocks authorization. A recipient or project change can still commit after the final database check.

The Postmark client uses one POST with a 5-second timeout, a 16 KiB response cap, and redirects disabled. HTTP 200 with `ErrorCode` zero records `sent`. HTTP 400, 413, 415, or an inactive recipient reply with HTTP 422 and `ErrorCode` 406 records `dead`. Other provider failures use the outbox retry schedule. Receipts exclude the request, provider response content, recipient, credential, and endpoint. [Postmark client](../../lib/magiclink/postmark.mpl)

Every request includes the same `Metadata.message_key` across retries. The key supports correlation. Delivery remains at least once because a provider acceptance followed by a lost `sent` receipt can lead to another request.

## Run the gate

Run from the repository root with the pinned native Mesh compiler and runtime.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin services/worker/notifications/drain/tests/verify.py
```

The gate passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and disposable PostgreSQL 17.11. It applied the migration chain, rolled back and reapplied the email migration, and used a synthetic Postmark server bound to loopback. The witness checked exact event values, test tagging, retry scheduling and identity, terminal failures, redirect refusal, scoped grants, stale leases, revocation, and deletion. Canary checks covered raw bodies, sample rows, instance labels, unsafe headers, and provider echoes. The sign-in email regression also passed against its loopback provider. [Executable email drain gate](../../services/worker/notifications/drain/tests/verify.py) · [Sign-in email gate](../../lib/magiclink/tests/verify_http.py)
