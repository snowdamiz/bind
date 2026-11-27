# Durable alert metric evaluation

The pinned Mesh worker fixture passed against disposable PostgreSQL 17.11. It reads the stored rule, shard watermark, deletion epoch, and prior instance state, then runs the same evaluator and publication functions available to the worker. The fixture supplies synthetic measurements and a controlled clock. [Executable gate](../../services/worker/alerts/tests/verify_metric_store.py)

- Persisted pending and recovery timers survive fresh processes and keep their exact nanosecond values. The configured cadence skips early and repeated evaluations. Three failures mark the instance degraded without advancing its horizon.
- Concurrent attempts from the same snapshot produce one commit. Updating the rule version or deletion epoch between read and write rejects the late result. The fixture verifies separate states for two tenants that share rule and instance keys.
- An eligible firing or recovery writes an incident and a real outbox entry. Refusing a second channel rolls back the earlier enqueue, the incident, and the instance cursor. A retry produces one notice. A silence preserves the incident event and queues zero messages. Reopening at the exact 30-minute boundary counts as a flap in both stores.

## Worker entry points

Apply `20261127073500_notification_outbox` and `20261127073600_alert_metric_instances` before running this path. Use `start_metric_attempt` with trusted project and shard placement, `plan_metric_attempt` with the immutable rule source, then `evaluate_metric` with an authorized observation. Use the captured deletion exclusions and epoch for the measurement. Pass `HoldMetric` directly to publication when the planner returns it. [Metric store](../../services/worker/alerts/metric_store.mpl)

`publish_metric_attempt` commits the cursor, incident events, and eligible outbox rows in one scoped transaction. It selects current channels from the rule and severity defaults under project authority. The fixture verifies rollback after a route conflict and successful retry after disabling that channel. The outbox payload carries only the incident ID, event sequence, and event kind. A sender can read the authorized event to render its message. [Metric publisher](../../services/worker/alerts/metric_publish.mpl) · [Outbox contract](notification-outbox.md)

Production scheduling, serving-replica rollup coverage, and provider delivery still need wiring. The fixture covers threshold rules. Event-position persistence, rule-edit reconciliation, quota escalation, and hourly digest publication remain open. Attempts requiring quota escalation or digest delivery fail before committing their state.

~~~sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin python3 -B services/worker/alerts/tests/verify_metric_store.py
~~~
