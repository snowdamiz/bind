# Chat tool create_alert

`ChatCreateAlert.prepare_create_alert` takes a checked `ChatToolCall`, the authenticated `ChatToolScope`, a zero-based call index, and trusted preview readers. It validates the rule with `Alerts.Spec.decode_rule` and requires 1 to 16 explicit, active channel IDs in the scoped project. The turn ID and call index determine the draft rule ID. The draft holds the canonical policy, exact channel IDs, and the available snapshot evidence for developer review. The model receives fixed status and error fields through `create_alert_model_output`. [Implementation](../../services/api/chat/tools/create_alert/chat_create_alert.mpl)

The readers receive the fixed cutoff, scoped rule, registry epoch, and deletion exclusions. The current window ends at the minute-rounded earlier of the delayed cutoff and the watermark. The backtest covers 14 days ending at the same horizon. Missing, stale, or oversized evidence yields a coverage status with no value or incident count. A second scoped transaction rechecks channel eligibility and rejects the draft if the deletion or registry epoch changed.

Confirmation, production preview readers, and WebSocket wiring are outside this gate. Rules without a metric query return unavailable evidence. The fixture stages the unchanged `Alerts.Spec` source because the pinned compiler reports duplicate private `Shape` types when it loads the full API and chat contract together. API integration also needs a confirmation path for explicit channels because the current alert HTTP validator accepts project defaults only.

## Verification

The fixture passed with Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088` on disposable PostgreSQL 17.11 and the cached PostgreSQL 18.7 image. It exercised tenant, thread, and editor checks under `bind_api`, active and ineligible channels, invalid rules, replay identity, missing and stale evidence, and the deletion epoch check. The success case carried 50 current readings and the supplied backtest count. Alert, incident, outbox, audit, and channel row counts stayed fixed. The fixture supplies the evidence payloads. [Fixture](../../services/api/chat/tools/create_alert/tests/verify.py)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/pinned/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/api/chat/tools/create_alert/tests/verify.py
```
