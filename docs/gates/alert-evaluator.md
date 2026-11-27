# T8.2 alert time and transition gate

The pure worker package evaluates six metric rules and two event rules. It accepts the typed evaluation fields of a validated T8.1 rule, a previously committed instance snapshot, and observations from the caller. It returns a typed proposal for state and incident effects. The evaluator has no clock reads or I/O. [T8.1 rule contract](alert-rules.md) · [Section 12](../plan/12-alerts.md) · [Worker evaluator](../../services/worker/alerts/alert_evaluator.mpl)

## Metric input

Use the normalized T8.1 fields for the typed rule. Pass `window`, `delay`, `for` and `resolve_after` in nanoseconds and map `no_data: "ok"` to `NoDataPolicy.Recover`. The caller owns enabled and broken rule checks, cadence and the chosen measure. Keep one logical instance per scoped series and use the same rule version and instance when consuming a planned read.

`plan_metric` computes a half-open window ending at the earlier of the delayed cutoff and the watermark, floored to a minute. A missing watermark or one older than five minutes produces a status-only proposal. Quota uses the delayed cutoff with PostgreSQL counters and has no loader dependency. `MetricRead` also provides the comparison range for change rules, including the range to use when a query implements it with IR `previous_period`. Evaluate only the observation read for that plan.

| Rule | Observation from the caller |
| --- | --- |
| Threshold | The finite scalar for the selected measure. Distinct recovery thresholds use strict comparisons on the recovery side. Equal thresholds use the complement of the configured firing comparison. |
| Change | The current and comparison scalars for the same series. Both the percentage and absolute delta must exceed their floors. Percent change uses the absolute prior value. A nonzero move from zero clears the percentage floor and still has to satisfy direction and absolute delta. |
| Anomaly | The scalar and ordered quartiles for the appropriate baseline. Under 24 hours provide `AnomalyHistoryTooShort`. From 24 hours to seven days provide the trailing-day quartiles. From seven days provide the relevant hour-of-week quartiles. The absolute delta is measured from P50. Recovery uses the inclusive band with `max(k - 1, 0)`, using the fallback factor while the trailing-day baseline applies. |
| Absence | The newest visible qualifying activity in `[horizon - lookback, horizon)`. An empty lookback makes the instance ineligible to fire. Activity in the last minute clears pending, using the hold interval instead if it is shorter. Older activity supplies a direct proof of silence. Fire once the entire configured hold range is empty. A zero hold uses an empty rule window as the first evidence of absence. |
| Ingestion stopped | For each production service, supply the newest accepted record, the number of active hour buckets in the last 24 hours, and P95 lateness in nanoseconds. The last 15-minute range must be empty and at least 20 hour buckets active. Lateness over five minutes holds state. A recent accepted record can start recovery after the service falls below 20 active hours. |
| Quota | A nonnegative percentage for one quota and billing period as of the horizon. Keep the period in the instance key. Use the highest configured threshold reached and emit an escalation when a firing first reaches a higher threshold. |

An actual missing result uses `NoRows`. A missing comparison value is also a missing result. `Keep` preserves the phase and advances the successful horizon. `Recover` contributes recovery evidence. A completed absence eligibility lookup returns `AbsenceActivity(None)` when the instance has no recent history. It clears pending and supplies no evidence to resolve a firing instance.

Pending and recovery timers for sampled observations use data horizons. The next observation after an explicit error, hold or no-data gap starts a new run of evidence. A later successful silence observation can cover a gap when the authoritative latest record proves the whole range empty. A skipped scheduler tick is evaluated at the next current horizon. Worker errors preserve the phase and successful cursor, record a typed `last_error`, and mark evaluation degraded after three distinct consecutive failures. A successful observation clears the error count. A delayed watermark holds the prior error count and clears on the next advancing successful observation. [Observation and effect types](../../services/worker/alerts/alert_types.mpl)

## Event input

The trusted caller constructs event observations after validating the producer, tenant, rule scope and instance identity. A registry observation carries the environment and the count of consecutive records with severity 17 or higher from the start of the template's history. Clears come from an authorized acknowledgement or a current source observation proving 24 hours of quiet for that template. Drift findings carry their severity. Drift clears come from the matching PR closure, a newer report below the rule level, or an authorized inbox acknowledgement. Event signals fire immediately and authorized clears resolve immediately. Events skip pending.

Consume from the source in order. Each observation carries a durable position scoped to the instance and a nondecreasing effective timestamp. Same-time observations can have distinct positions. Use `AdvanceEventTime` to expire a flap or age a healthy event instance only when the caller has consumed the source through that point. It carries no trigger or recovery evidence. A failure leaves the point unconsumed so a fresh attempt can retry it. [Event evaluation](../../services/worker/alerts/alert_evaluator.mpl)

## Atomic commit contract

The caller supplies a monotonically ordered attempt token per logical instance. Allocate the token when the attempt starts and keep it on the read result. Repeating the same attempt token is a no-op. A planned metric read binds the exact horizon and base snapshot. A retry after a committed error needs a new attempt token and a fresh observation. Work with `Decision.Apply` or `MetricPlan.HoldMetric` as follows.

1. In one PostgreSQL transaction, check the project and instance scope and confirm that the rule head and version used for the proposal still own the instance. Write the next snapshot by comparing its existing `last_attempt` to `expected_attempt` with null-safe equality. An initial insert requires a unique instance key and the same absent-row semantics under conflict.
2. Carry the progress guard into that write. For `MetricThrough(h)`, update only when `evaluated_through` is null or strictly less than `h`. For `EventThrough(point)`, require a strictly newer event position and an equal or newer effective timestamp. For `StatusOnly`, preserve both progress fields. A lost comparison means discard the proposed effects and reload before planning more work.
3. If the state write wins, apply effects in order to the incident and write any outbox rows in the same transaction. Use the outbox's stable deduplication key and serialize updates to incidents shared by multiple instances. Route `HourlyDigest` effects to the digest. Use `Closed` to finalize the old incident, including when one proposal closes it and opens a new one at the same horizon. Commit the whole write together.

A resolved instance reopens the same incident through its 30-minute deadline. The third reopening in a rolling 24 hours starts digest routing. Six hours of established healthy state ends it. The package carries per-instance flap state and routing intent. The caller owns rule-level presentation and digest aggregation.

The rest of T8.2 owns the canonical-spec adapter, due-rule selection, shard watermark acquisition, batched and scoped ClickHouse and PostgreSQL reads, grouping, source cursors, event authorization and the instance transaction. Baseline jobs, event consumers, incidents, acknowledgement persistence, silence policy, outbox storage, digest delivery, and preview and backtest entry points still need wiring. [T8.2 task](../plan/21-task-breakdown.md#p8-alerts-section-12)

## Verification

On macOS arm64, Mesh 0.1.8 built from the Bind pin `61f423a8a32eff8ab929df84c10411b17e5ff088` ran **13 passing native Mesh tests**. All eight rule types have time-travel cases. The six metric rules cover pending, firing, recovery and return to healthy. The two event rules cover immediate firing and clearing, reopening and expiry. The fixture exercises duplicate and overlapping work, missing or stale watermarks, quota independence, same-time event positions, error retries and degradation, no-data behavior, hysteresis, flap expiry and digest reset. In temporary copies, tests failed as expected when the metric snapshot check was removed, exactly five minutes of watermark age was rejected, or equal event timestamps were rejected. [Executable gate](../../services/worker/alerts/tests/evaluator.test.mpl)

Formatter and linter checks passed. The existing worker binary compiled, and a separate Mesh consumer imported the evaluator through a path dependency and ran it. Tests use synthetic observations and require no services or network calls. Temporary builds and fixtures were removed.

Run from the repository root with the pinned compiler and runtime archives.

~~~sh
MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  MESH_TEST_RT_LIB_PATH=/path/to/libmesh_test_rt.a \
  /path/to/meshc test services/worker/alerts
/path/to/meshc fmt --check services/worker/alerts
/path/to/meshc lint services/worker/alerts
~~~
