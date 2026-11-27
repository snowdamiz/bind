# Incident storage contract

The evaluator applies incident changes through `public.alert_observe_incident` as `bind_worker`. Call it in the evaluator's PostgreSQL transaction with `bind.org_id` and `bind.project_id` set locally. The caller can use the same transaction to advance evaluator state and enqueue an eligible notice.

```sql
SELECT public.alert_observe_incident(
    $1::bigint,      -- project ID
    $2::text,        -- alert rule ID
    $3::bigint,      -- expected live rule version
    $4::bigint,      -- deletion epoch used to read evaluation data
    $5::text,        -- canonical instance key, empty string for a scalar
    $6::timestamptz, -- stable evaluation horizon
    $7::text,        -- firing, resolved, renotify, or sample
    $8::numeric,     -- exact measured value, or SQL NULL when unavailable
    $9::jsonb        -- current env, service, or event_type labels, as strings
);
```

Pass one firing, recovery or due repeat observation per instance and horizon. For a fingerprint, submit horizons in order. Distinct instances can share the same horizon. If an evaluation loses a race to a newer horizon, discard that evaluation's state write and use a fresh observation. A `sample` with a numeric value can raise the peak of an actively firing instance. It merges by maximum and produces no history event or notification.

The function reads the grouping and severity from the live, enabled rule version. A rule-scoped fingerprint uses the rule ID. An instance-scoped fingerprint uses the rule ID and the instance key. An incident keeps its opening rule version and severity. Each worker event records the version that produced it, the exact evaluated value, the instance key and its labels. A final instance recovery resolves the group. A refire within 30 minutes, including the endpoint, reopens that incident and starts a new acknowledgement cycle. An eligible firing notice starts the 10-minute interval for subsequent joins.

| Result status | Meaning |
| --- | --- |
| `applied` | The function recorded one event. The result includes `incident_id`, `event_sequence` as a decimal string, and `disposition`. |
| `duplicate` | The transition already committed. The result includes the original event identity when one exists and a disposition of `none`. |
| `no_event` | The observation produced no incident event. A sample can still raise the peak. |
| `observation_conflict` | A transition reused an identity with a different kind, value, or labels. |
| `stale_observation` | A later horizon already advanced the fingerprint, or the observation predates retention. |
| `rule_authority_changed` | The expected version ceased to be the enabled head. |
| `project_authority_changed` | The deletion epoch changed or the deletion journal blocks the evaluation. |
| `scope_denied` or `invalid_observation` | The transaction scope or input failed validation. |

Only an `applied` result with disposition `firing`, `resolved`, or `renotify` is eligible for enqueueing. Use the project ID, incident ID and event sequence as the stable event identity when deriving per-channel idempotency keys. Enqueue in the same transaction as the observation and its state write. Suppression uses the database clock and the triggering instance's scope labels. A matching window ID stays in stored history after the window is deleted. Acknowledgement stops `renotify` and leaves recovery eligible.

`public.alert_prune_incident_history(project_id)` is a scoped `bind_worker` call for scheduled retention. It prunes events and observation receipts older than 13 months. Resolved incidents age out 13 months after recovery. Active incidents and their sequence counters survive cleanup.

The worker still needs to call the function and schedule retention. The notification renderer needs to account for suppression on any additional instances in a grouped notice. The caller also owns reconciliation when a rule edit removes instance keys or changes its grouping mode. [Scoped incident gate](../../../../docs/gates/alert-incidents.md)
