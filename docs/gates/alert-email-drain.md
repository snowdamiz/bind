# T8.4 alert email drain

## Configure the trusted worker

Apply `20261127083323_notification_email_activation`. Initialize the placement's Jobs database with `Jobs.migrate` and grant its runner permission to enqueue, run, and schedule jobs and configure `notify_email`. The runner owns the `bind-notify` namespace and configures two queue slots at startup. [Jobs operations](https://meshlang.dev/docs/concurrency/jobs-operations/) · [Migration](../../db/migrations/postgres/20261127083323_notification_email_activation.up.sql)

Use the trusted worker's systemd credential delivery for these files.

| Credential | Value |
| --- | --- |
| `notify_queue_database_url` | URL for the placement's Jobs database |
| `notify_database_url` | URL for the Bind database with the scoped `bind_worker` role |
| `email_api_key` | Postmark server token |

Set the following in the trusted worker's environment.

| Setting | Value |
| --- | --- |
| `BIND_NOTIFY_PROJECTS_FILE` | Path to the operator-managed assignments file. An unset path leaves the runner disabled. |
| `BIND_APP_ORIGIN` | Bare HTTPS origin used for alert links |
| `BIND_NOTIFY_POSTMARK_ENDPOINT` | Postmark HTTPS send URL. The gate uses the loopback HTTP exception. |
| `BIND_NOTIFY_EMAIL_SENDER` | Sender authorized in Postmark |
| `BIND_NOTIFY_DRAIN_MAX_ATTEMPTS` | Jobs attempt limit from 1 to 10. Defaults to 3. Jobs backs off from 1 second to at most 5 seconds. |

Use the field statistics assignment format for existing and newly onboarded projects. The JSON array contains a positive UInt32 `project_id` and a lowercase UUID `org_id` per project. Include each project once and keep the file within 65,535 bytes. Update the file atomically and restart the trusted worker to apply additions and reconcile cron registrations. Replicas that share the queue database need matching assignments. Every fresh attempt reads the current file before opening the outbox database. [Field statistics placement](dashboard-field-statistics.md) · [Worker startup](../../services/worker/notifications/drain/alert_email_service.mpl)

The trusted worker checks for due email at startup and waits five seconds between completed scans. The scan sees committed rows from the metric publisher and API test-fire path. It coalesces wakes for each assigned project while a wake is incomplete. A UTC cron schedule also wakes each project every minute. Each `notify.drain` v1 job runs on `notify_email` in a fresh process. The attempt takes up to eight rows, stops starting new rows after 35 seconds, and has a 60-second Jobs timeout. The next due scan wakes any remaining work. PostgreSQL owns the per-message retry times and recovers expired leases, including exhausted eighth attempts. [Outbox contract](notification-outbox.md#claim-authorize-and-finish)

## Call the drain

Import `AlertEmailConfig` and `drain_alert_email` from `AlertEmailDrain` in the `bind-alert-email-drain` Mesh package. Call `drain_alert_email(pool, project, config)` with a `bind_worker` pool, a `NotificationProject`, and deployment-owned configuration. The configuration contains the existing `Postmark` client settings and the HTTPS app origin. Apply the migration before calling the drain. [Mesh entry point](../../services/worker/notifications/drain/alert_email_drain.mpl) · [Migration](../../db/migrations/postgres/20261127081000_alert_email_drain.up.sql)

Each call claims at most one due row. A completed attempt returns `message_key`, a fixed `reason`, and the outbox `receipt`. The receipt gives the resulting state, attempt number, and next attempt time. An empty queue or a lost project or lease fence returns a status. A database error returns a fixed error and leaves any unfinished lease to the outbox recovery schedule. [Outbox contract](notification-outbox.md#claim-authorize-and-finish)

PostgreSQL applies the email transport filter before claiming a row or cleaning up an expired lease. Slack and webhook rows stay available for their own drains. Unsupported email message kinds are permanent failures. The email link destinations remain web integration work.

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

Run the production worker gate with the same compiler and PostgreSQL binaries.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin services/worker/notifications/drain/tests/verify_worker.py
```

Both gates passed with the Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`, disposable PostgreSQL 17.11, and synthetic Postmark on loopback. The worker gate rolls back and reapplies the activation migration. It checks sandbox exclusion, assignment fencing, cron registration and execution, and wake after an API test-fire commits. Two fresh attempts hold distinct leases at the provider. A retry records `retry,sent` with the same message key. The worker drains past the per-attempt limit, recovers an abandoned lease, and marks an expired eighth email attempt dead. Full row snapshots cover queued and exhausted Slack and webhook work. [Worker gate](../../services/worker/notifications/drain/tests/verify_worker.py)

The standalone gate checks exact event values, test tagging, retry scheduling and identity, terminal failures, redirect refusal, scoped grants, stale leases, revocation, and deletion. Canary checks cover raw bodies, sample rows, instance labels, unsafe headers, and provider echoes. [Standalone gate](../../services/worker/notifications/drain/tests/verify.py) · [Sign-in email regression](../../lib/magiclink/tests/verify_http.py)
