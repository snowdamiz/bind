# 12. Alerts and notifications

This section covers alert rules, how the `worker` evaluates them, the state machine, incidents, silences, channels, the notification jobs, what agents may do, chart annotations, noise control, and the alert history page. It refines flow 5 of section 2. Rules reuse the query IR of section 7.

## A rule is data built on the query IR

A rule is canonical JSON in Postgres. Each edit writes a new immutable version, as dashboards do.

```json
{
  "id": "alr_01JDB2K8P0",
  "spec_version": 1,
  "name": "Checkout P95 above 800 ms",
  "type": "threshold",
  "severity": "critical",
  "enabled": true,
  "query": {
    "kind": "scalar",
    "source": { "event": "evt_01JD8Q2KZZ" },
    "measures": [{ "name": "p95", "agg": "p95", "field": "fld_01JD8Q2M9C" }],
    "filters": [{ "field": "env", "op": "eq", "value": "production" }]
  },
  "condition": { "measure": "p95", "op": "gt", "value": 800, "resolve_value": 700 },
  "window": "5m",
  "every": "1m",
  "for": "5m",
  "resolve_after": "5m",
  "delay": "60s",
  "no_data": "keep",
  "incident_per": "rule",
  "channels": ["chn_01JDB2M001"],
  "renotify": "4h",
  "ownership": { "origin": "user", "pinned": false, "user_modified": [] },
  "provenance": { "created_by": "chat", "reason": "Asked for in thread thr_01JDB2J9AA." }
}
```

| Field | Meaning | Default |
| --- | --- | --- |
| `severity` | `info`, `warning` or `critical`. Selects default channels and repeat behavior. | `warning` |
| `query` | An IR query, or a built-in query (see below). The evaluator sets `time` from `window`, so a rule's query carries none. | Required for metric rules |
| `condition` | The measure, an operator from `gt`, `gte`, `lt`, `lte`, and the value. `resolve_value` is the hysteresis threshold. | `resolve_value` equals `value` |
| `window` | The span of data one evaluation reads | `5m` |
| `every` | Cadence. One of `1m`, `5m`, `15m`, `1h`. | `1m` on rollups, else `5m` |
| `for`, `resolve_after` | How long the condition, or the recovery, must hold | `5m` each |
| `delay` | Lateness tolerance | `60s` |
| `no_data` | `keep` leaves the state unchanged. `ok` treats no rows as recovery. | `keep` |
| `incident_per` | `rule` groups all instances into one incident. `instance` opens one each. | `rule` |
| `channels` | Channel IDs. An empty list uses the project's defaults for the severity. | Empty |
| `renotify` | Repeat interval while firing and unacknowledged | `4h` for `critical`, off otherwise |
| `ownership`, `provenance` | Same meaning as on an `ItemSpec` (section 7) | |

Two query forms are allowed.

- **An IR query** of kind `scalar`, or of kind `breakdown` with one group field. A `breakdown` rule has one instance per group value, at most 50. Logical SQL is not allowed in a rule, because its cost cannot be bounded or batched.
- **A built-in query**, written as `{ "builtin": "error_rate", "scope": { "env": "production" }, "group_by": ["service"] }`. The built-ins are `log_count`, `error_count`, `error_rate`, `event_count` and `active_actors`. The `query` module owns them as fixed query forms optimized for the rollup tables. Each one is shorthand for a project-scoped IR query (section 7) that prefers eligible clean rollup buckets. For dirty buckets the module reads visible base rows or waits for rebuild (section 6). Errors are records with severity 17 or higher, the OpenTelemetry ERROR and FATAL range (research: platform-facts.md).

Saving a rule runs checks 1 to 4 of section 7 (shape, references, compilation, execution), stores the measured cost, and runs the backtest described under noise control. When the registry retires a field or an event type that a rule uses, the rule becomes `broken`, stops evaluating, and notifies its owner once. Drift analysis reports that case before the commit lands (section 11).

## Eight rule types in two classes

The evaluator runs metric rules on a cadence. An event rule opens an incident when another component writes an event row.

| Type | Class | Fires when | Reads | Extra fields |
| --- | --- | --- | --- | --- |
| `threshold` | Metric | The measure passes `value` | IR or built-in | None |
| `change` | Metric | The measure differs from the same window one `offset` earlier by more than `pct` percent and by more than `min_delta` | IR or built-in | `offset` (`window`, `1d`, `7d`), `pct`, `direction`, `min_delta` |
| `anomaly` | Metric | The value leaves the band of its hour-of-week slot | Built-in only | `k`, `direction`, `min_delta` |
| `absence` | Metric | An instance that sent data within `lookback` sends none for `for` | A count, IR or built-in | `lookback`, default `24h` |
| `ingestion_stopped` | Metric | A production service accepts no record for 15 minutes after it sent records in at least 20 of the last 24 hours | `log_count` by `env` and `service` | None |
| `quota` | Metric | Usage crosses 80% or 100% of the daily ingest quota, the monthly spend cap, or the fair-use cap on AI | Usage counters in Postgres (section 13) | `thresholds` |
| `new_error_template` | Event | The registry creates a `Template` whose first 5 records have severity 17 or higher | The registry's new-template row | `env`, `min_count` |
| `drift` | Event | A drift report publishes a finding at or above `level` | `drift_reports` (section 11) | `level` |

Notes on four types:

- **`change`.** `min_delta` is an absolute floor. Without it, a move from 1 to 3 is a 200% change. The offset `window` compiles to the IR's `compare: previous_period`. The offsets `1d` and `7d` run a second query with an absolute range.
- **`anomaly`.** A daily `alerts.baselines` job computes P25, P50 and P75 of the measure per hour-of-week slot over the last 28 days, in one visibility-aware query per rule, and stores 168 rows per instance in `alert_baselines`. The band is P25 minus `k` times the interquartile range up to P75 plus `k` times that range. `k` starts at 3 and is tuned from the flap rate. The quartiles tolerate a past incident inside the 28 days, so no otherwise visible data is excluded on account of incidents. With under 7 days of history, the baseline is the last 24 hours with no seasonality and `k` is 4. With under 24 hours, the rule is not armed, and the alerts page says so.
- **`ingestion_stopped`.** The regularity test keeps nightly batch jobs and idle staging services from firing. The message includes the gateway's per-project reject counts by reason for the same window (section 6), so a revoked key or a spent quota is named as the cause.
- **`quota`.** It reads Postgres only, runs every 5 minutes, opens one incident per quota and billing period, and emails the organization's owners and admins by default.

## Evaluation runs once a minute with few queries per project

**Cadence.** A `Jobs` cron schedule in the `worker` enqueues `alerts.evaluate` every minute, unique per partition and minute. Mesh cron has five fields, so one minute is the finest cadence (research: mesh-lang.md). One partition serves launch. Partitions split by `hash(project_id)` when one attempt cannot finish in time.

**Time budget.** Each attempt is a fresh OS process with a 60-second default handler timeout (research: mesh-lang.md). An attempt stops taking new projects after 45 seconds. Rules it did not reach keep their state and go first in the next tick. The evaluator skips a missed tick and never replays it, because every tick evaluates up to the current horizon.

**Horizon and lateness.** The evaluator never reads the newest data.

- `horizon` is the earlier of `now - delay` and the shard watermark, rounded down to the minute. The watermark is the exclusive, nondecreasing minimum across unretired registered streams of the latest loaded flush time or initial registration floor (section 6). A stream remains in that minimum until retirement commits; if the last stream ends, retain the last watermark. Gateway heartbeats advance it on quiet active streams. During target recovery, pause watermark consumers until the target is verified.
- A rule reads `[horizon - window, horizon)`. The default `delay` of 60 seconds covers the SDK's 5-second flush, the gateway's 500 ms group and the 30-second time-to-queryable target of section 6.
- When a watermark is more than 5 minutes old, metric rules for that shard hold their state and the alerts page shows "evaluation delayed". No customer is notified, since the fault is the service's own and section 6 already pages the operator. Without this rule, a stalled loader would fire every `absence` and `ingestion_stopped` rule.
- Device logs can arrive hours late, and rollups key on event time. The evaluator never reopens a closed window. The rule editor proposes a `delay` equal to the P95 of `ingest_ts - ts` for the source over 24 hours, capped at 1 hour. `ingestion_stopped` skips a service whose P95 lateness exceeds 5 minutes.

**Idempotence.** Each rule instance stores `evaluated_through`. The evaluator steps an instance only when `horizon` is later, and its `UPDATE` carries the same guard. A repeated or overlapping attempt changes nothing. `for` and `resolve_after` are measured between horizons, in data time, so lag or a skipped tick cannot shorten them.

**Batching.** The evaluator groups a project's due rules by source table, window and horizon. Each group compiles to one `SELECT` with one `-If` aggregate per rule, such as `sumIf(count, <rule filter>)`. A `breakdown` rule gets its own grouped query. The tenant rule of section 6 holds, so one query reads one project and nothing batches across projects.

**Rollups first.** The `query` module answers from `template_counts_1m` or `event_counts_1m` when the bucket is eligible and clean, the measure is a count, bytes or distinct actors, and every filter is a rollup key. Clean counts come from `template_counts_1m`, normally current within a minute. Distinct actors come from `event_counts_1m`, which a durable job fills about 3 minutes behind the watermark (section 6), so a rule on `active_actors` uses a `delay` of at least 5 minutes. Closed buckets can become dirty even though an evaluated horizon is not reopened. Use the same visible base-row fallback or wait as other queries; if a valid result cannot be obtained within the evaluation budget, hold state and do not advance `evaluated_through` or notify from stale data. Invalidate affected stored anomaly baselines and rebuild before using them. Any other rule reads `events` for its window only, inside the ordering key `(project_id, event_id, ts)`.

**Limits.** These are starting values.

| Limit | Value |
| --- | --- |
| Evaluation query | 2 seconds and 50 million rows read, against 5 seconds and 500 million for a dashboard item |
| Rule not on rollups whose test run read over 5 million rows | `every` of at least `5m` |
| Rules per project | 100, of which 20 not on rollups |
| Concurrent evaluation queries per attempt | 8 |

At 1,000 projects with two batched queries each, the evaluator sends about 33 small rollup queries per second. With 8 in flight, each query must finish in 180 ms on average to fit the 45-second budget. Section 17 load-tests both numbers.

**No model.** Evaluation, state changes and message text are plain code. An evaluation error or a timeout leaves the state unchanged and sets `last_error`. Three in a row mark the rule `degraded` in the web app. A rule never fires because of an error.

## Each rule instance is a four-state machine

```mermaid
stateDiagram-v2
  [*] --> ok
  ok --> pending: condition true
  pending --> ok: condition false
  pending --> firing: held for the whole for period
  firing --> resolved: recovery held for resolve_after
  resolved --> firing: condition true within flap window
  resolved --> ok: flap window passed
```

| From | To | When | Effect |
| --- | --- | --- | --- |
| `ok` | `pending` | The condition is true at a horizon | Stores `pending_since` |
| `pending` | `ok` | The condition is false | Clears `pending_since`. Sends nothing. |
| `pending` | `firing` | The condition was true at every horizon for `for` | Opens or joins an incident. Enqueues a `firing` notification job. |
| `firing` | `resolved` | The recovery condition was true for `resolve_after` | Resolves the incident when its last instance resolves. Writes a `resolved` row. |
| `resolved` | `firing` | The condition is true again within the 30-minute flap window | Reopens the same incident and counts one flap |
| `resolved` | `ok` | The flap window passes | Closes the incident for good |

- **Hysteresis.** Recovery uses `resolve_value` for `threshold` rules. The example fires above 800 and recovers below 700. An `anomaly` rule recovers inside the band of `k - 1`.
- **Minimum duration.** `for` of `0m` fires at the first true horizon.
- **Flapping.** Three reopenings in 24 hours mark the rule `flapping`. Its messages then merge into one hourly digest until it stays `ok` for 6 hours.
- **Event rules.** They move from `ok` to `firing` when the event row arrives. A `new_error_template` incident resolves on acknowledgement or after the template is quiet for 24 hours. A `drift` incident resolves when the pull request closes, when a newer report has no finding at the level, or on acknowledgement in the drift inbox.

Each state change, its notification jobs and its incident update commit in one Postgres transaction, through `Jobs.enqueue_in`.

## Incidents group firings and carry acknowledgement

An incident is what a person sees and acts on. An instance is one evaluated series.

- **Grouping.** By default one rule has at most one open incident, and firing instances attach to it. A rule grouped by `service` that fires for 12 services sends one message that lists 12, and later instances update the incident with no new message for 10 minutes.
- **Deduplication.** The fingerprint is the rule ID plus the instance key, or the rule ID alone under `incident_per: rule`. An open incident with the same fingerprint absorbs every new firing.
- **Storms.** When more than 5 incidents open in one project within 10 minutes, each channel gets one summary message that links to the alerts page.
- **Acknowledgement.** A member acknowledges in the web app. Acknowledgement stops repeats. The incident stays open until the rule recovers, and the `resolved` message is still sent.
- **Record.** `incidents` stores the rule version, severity, opening value, peak value, instance list, times, and who acknowledged. `incident_events` stores every transition with the evaluated value. Both keep 13 months, like `events`.

A silence stops messages and nothing else. The evaluator still steps a silenced instance, and its incidents still appear in history, marked as silenced.

| Object | Matches | Time |
| --- | --- | --- |
| Silence | Rule IDs, or scope labels (`env`, `service`, event type) | A start, an end and a reason. The end is required. |
| Maintenance window | The same matchers | A weekly schedule with weekday, start time, duration and time zone |

## Three channels at launch

| Channel | Setup | Send | Permanent failure |
| --- | --- | --- | --- |
| Email | A project member, or an outside address that confirms through a link | The email provider's HTTP API, shared with the sign-in emails of section 13. Mesh has no SMTP (research: mesh-lang.md). | A hard bounce disables the address |
| Slack | **Add to Slack** with the `incoming-webhook` scope only. Slack returns `incoming_webhook.url`, `channel` and `channel_id`, and the URL contains a secret (source: S1). | One POST of JSON with `text` and `blocks` | `channel_is_archived`, `no_service` and `channel_not_found` mark the channel `broken` |
| Webhook | An HTTPS URL. The service generates the secret. | One POST signed per the Standard Webhooks specification (source: S3) | A 410 response disables the endpoint |

**Slack.** The scope grants posting to the one channel the installer picked, and the channel cannot be overridden per message (source: S1). The app holds no bot token and reads nothing. Acknowledgement from inside Slack needs interactivity and waits for a later release. Messages link to the incident page.

**Webhook.** Each request carries `webhook-id`, `webhook-timestamp` and `webhook-signature`. The signature is `v1,` plus the base64 HMAC-SHA256 of `id.timestamp.body`. The secret is 32 random bytes shown once as `whsec_` plus base64 (source: S3). `webhook-id` is the notification's idempotency key and stays the same across retries, so a receiver can drop a repeat. During a secret rotation the header carries two signatures for 24 hours. The body is `{ "type": "incident.firing", "timestamp": ..., "data": {...} }` and stays under 20 KB. Types are `incident.firing`, `incident.resolved`, `incident.acknowledged` and `test`. Mesh has HMAC-SHA256 today. Its base64 encoder is unconfirmed in the research, so the build checks for it first.

**Outbound safety.** A webhook URL is customer input that the `worker` calls from inside the service network. The sender requires HTTPS, resolves the host, refuses private, loopback, link-local and metadata addresses, connects to the resolved address, follows no redirect, waits at most 10 seconds, and discards the response body. The specification names internal-network access as the main risk (source: S3).

**Content.** A message carries the rule name, severity, value, threshold, instance labels, times and links. It carries no log body and no sample row. A `new_error_template` message shows the template's literal text with holes masked. A group label taken from a field with a PII class other than `none` is replaced by a count. Messages leave the service's US systems for mail servers and Slack, so they hold nothing that section 14 would redact.

**Later.** PagerDuty comes first after launch. Its Events API v2 takes a routing key and follow-up events that acknowledge or resolve an existing alert (source: S4), which maps onto the incident states. Atlassian stopped selling Opsgenie on 2025-06-04 and shuts it down on 2027-04-05 (source: S5). The plan drops an Opsgenie channel. Jira Service Management is built if a customer asks.

## Notifications are durable jobs

Each message is one `notify.send` job on the `notify` queue of Mesh `Jobs` (D22). Bind keeps no outbox table of its own.

- **Idempotency key.** The key is a hash of incident, channel, kind and sequence number. The evaluator enqueues with `Jobs.enqueue_in` in the transaction that changes state, with the key as the job's `unique` key and `request_key`. An evaluator that reruns cannot create a second message, and a rolled-back transaction enqueues nothing.
- **Sender.** The `notify` runner sets `listen: true`, so it wakes as soon as the transaction commits, and falls back to polling. The handler sends the message and records each attempt in `notification_deliveries`, which the incident page reads. Job rows are pruned, so they are not the history.
- **Retries.** Eight attempts at 0 s, 5 s, 30 s, 2 min, 5 min, 15 min, 30 min and 1 h, with `max_attempts: 8`. The handler returns `retry_after` with the next delay from this list, so the schedule does not depend on the exponential backoff of `Jobs`. The Standard Webhooks specification suggests a schedule that spans days (source: S3). An alert that arrives a day late misleads, so this schedule ends after about two hours. After the last attempt, the handler enqueues one email to the project's admins and returns `discard`. Three discarded messages in a row mark the channel `failing`.
- **Pacing.** Slack allows about one message per second per channel with short bursts, and answers 429 with `Retry-After` (source: S2). On a 429 the handler returns `snooze` with the `Retry-After` delay, which keeps the attempt budget. Spacing messages one second apart per channel needs per-key rate limits in `Jobs` (M33).
- **Delivery guarantee.** Delivery is at least once. A crash after the provider accepted a message and before the job settles sends it again. The key travels as `webhook-id` and as the email provider's idempotency header where one exists, so those receivers can drop the repeat. A Slack webhook cannot. Section 2 says a retry never sends twice. That holds for evaluator retries, not for this crash window.

## Agents write rules, and plain code evaluates them

| Rule | Who creates it | State at creation |
| --- | --- | --- |
| `ingestion_stopped` for production | The system, when a project's first records arrive | Enabled. Emails the project's owners until a channel exists. |
| Error-rate spike. An `anomaly` rule on `error_rate`, grouped by `service`, with `min_delta` of 2 percentage points. | The system, at the same time | Enabled |
| `quota` | The system, for every organization | Enabled. Cannot be deleted. |
| `drift` at `breaking` | The system, when the first repository is linked (section 11) | Enabled |
| `new_error_template` | Suggested after 7 days, once the first wave of new templates has passed | Off until accepted |
| Rules on dashboard items | Suggested by the dashboard agent for agent-built items, such as a latency tile or a revenue series | Off until accepted |
| Any rule a user asks for | The chat agent's `create_alert` tool (section 9) | Enabled after the user confirms the preview |

The starter set is the first two rows. The system rules carry `origin: system`.

- An agent suggestion is a full rule spec that passed the save checks. The dashboard agent may suggest a rule only if its backtest opens at most 3 incidents in 14 days.
- `create_alert` shows the rule, its current value and its backtest before it saves. The model may write `name` and `provenance.reason`. It writes no number that a query did not return.
- An agent cannot change a rule with `origin: user` or any path in `user_modified`. The weekly review of section 8 may propose a new threshold for a flapping agent rule, as a suggestion.

## Incidents and deploys annotate charts

Section 7 lets a `timeseries` item overlay annotations. `GET /v1/projects/{project}/annotations` builds them on read from three tables.

| Source | Row comes from | Drawn as |
| --- | --- | --- |
| Incidents | `incidents`, from opening to resolution | A shaded span with the rule name and severity |
| Deploys | `deploys`, written by `release.record` on a `deployment_status` event, by `repo.sync` on a push to a tracked branch, and by the loader on the first record of a new `release` | A vertical line with the release and a link to the commit |
| Parser changes | The registry's spec versions | A vertical line with a link to the diff |

An incident shows on an item when the rule and the item share an event type, or when the rule is project-wide. Deploys deduplicate by service and commit within 10 minutes. A chart draws at most 50 annotations and collapses the rest into counts. Test incidents never appear.

## Noise control and alert quality metrics

Noise is controlled where a rule is saved and where it sends.

- **Backtest at save.** One `series` query at the rule's window over the last 14 days feeds a replay of the state machine. The editor shows how many incidents the rule would have opened and warns above 10.
- **Defaults that damp.** `for` of 5 minutes, hysteresis, the flap window, grouping per rule, the storm summary, and `renotify` off below `critical`.
- **Weekly report.** The alerts page lists each rule's incidents, flaps, acknowledgements and silenced time. It marks a rule that was silenced for more than half of the last 30 days and a rule whose last 10 incidents nobody opened.

| Metric | Definition | Target |
| --- | --- | --- |
| Actionable rate | Incidents acknowledged or opened by a member before they resolve, over all incidents | 50% or more |
| Flap rate | Reopenings over incidents | Under 10% |
| Messages per incident | Median notification jobs per incident | 2 |
| Detection delay | From the end of `for` in data time to the provider's acceptance, for a `1m` rollup rule | P95 under 150 seconds |
| Delivery success | Notification jobs completed within 60 seconds of enqueue | 99.5% |
| Tick health | Duration of `alerts.evaluate`, and missed ticks | P95 under 20 seconds, zero missed per day |
| False stops | `ingestion_stopped` incidents that overlap a stale watermark | Zero |

The targets are starting values. The 150 seconds are 60 of `delay`, 60 of cadence and 30 for evaluation and sending. Test incidents are excluded from every metric. The service's own monitoring (section 15) watches the time of the last finished tick and pages the operator when it is older than 3 minutes, because a stopped evaluator sends nothing.

## Every rule and channel can be tested, and every incident keeps its history

- **Test a channel.** **Send test** enqueues a `test` notification job with a sample payload marked `"test": true`. It takes the same path as a real message, signature included.
- **Test a rule.** **Evaluate now** runs the rule against the current horizon and shows the value, the condition result, the next state and the backtest. It changes no state. **Fire test incident** opens an incident marked `test` that sends to the rule's channels and resolves after 5 minutes.
- **History list.** The page lists incidents newest first, with filters for rule, state, severity, service and time.
- **Incident page.** It shows a `timeseries` of the rule's measure with the threshold or band drawn on it, every transition with its evaluated value, every message with its delivery status and attempts, the silences that applied, and who acknowledged. The chart is recomputed from the rule's query, so the store keeps values at transitions only.
- **Rule page.** It shows the rule's versions with diffs, its health (`ok`, `degraded`, `broken`, `flapping`, not armed), its last evaluation, and the weekly numbers above.

## Build units

| Unit | Size | Depends on |
| --- | --- | --- |
| Rule spec, validator, versions, built-in queries | M | The `query` module, section 7 validation |
| Evaluator: tick, horizon, batching, state machine | L | Rollups and the shard watermark (section 6), durable `Jobs` |
| Baselines for `anomaly` | M | Evaluator |
| Incidents, silences, maintenance windows | M | Evaluator |
| The `notify` queue and `notification_deliveries` | S | Durable `Jobs` |
| Email channel | S | The email provider client (section 13) |
| Slack channel | S | A registered Slack app |
| Webhook channel with the address guard | M | The `notify` queue |
| Event rules for `drift`, `new_error_template` and `quota` | S | Sections 11 and 13, the registry |
| Annotations endpoint and `deploys` | S | Section 11 jobs |
| Backtest, test firing, history and rule pages | M | Evaluator, section 13 pages |
| Agent suggestions and `create_alert` | S | Sections 8 and 9 |

Only the founder can register the Slack app and its redirect URL. Two things wait on wall-clock time. An `anomaly` rule needs 7 days of data for a seasonal baseline, and the targets in the metrics table need weeks of design-partner traffic before they can be tuned.

## Sources read for this section

| Key | Page |
| --- | --- |
| S1 | https://docs.slack.dev/messaging/sending-messages-using-incoming-webhooks |
| S2 | https://docs.slack.dev/apis/web-api/rate-limits |
| S3 | https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md |
| S4 | https://docs.pagerduty.com/developer/events-api-v2-overview |
| S5 | https://www.atlassian.com/licensing/opsgenie |
