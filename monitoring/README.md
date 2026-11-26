# Bind Monitoring Rules (`monitoring/`)

Prometheus alerting rules and `promtool` unit-test fixtures for Bind services.

## Loader Unclaimed Segment Age (T1.4.4)

- **Rule file:** [`prometheus/rules/loader.yml`](prometheus/rules/loader.yml)
- **Unit tests:** [`prometheus/tests/loader_unclaimed_segment_age.test.yml`](prometheus/tests/loader_unclaimed_segment_age.test.yml)
- **Matching runbook:** [`docs/runbooks/loader-oldest-unclaimed-segment.md`](../docs/runbooks/loader-oldest-unclaimed-segment.md)
- **Metric contract:** [`services/loader/README.md`](../services/loader/README.md) (`GET /metrics` -> `public.loader_metrics(shard_id)`)
- **Protocol thresholds:** [`docs/plan/06-ingest-storage.md`](../docs/plan/06-ingest-storage.md) §6

| Alert | Expression | Hold (`for`) | Severity | Routing label |
| --- | --- | --- | --- | --- |
| `BindLoaderOldestUnclaimedSegmentAgeWarning` | `max by (shard) (bind_loader_oldest_unclaimed_segment_age_seconds{shard!=""}) >= 600` | `0s` | `warning` | `paging="false"` (working hours) |
| `BindLoaderOldestUnclaimedSegmentAgePage` | `max by (shard) (bind_loader_oldest_unclaimed_segment_age_seconds{shard!=""}) >= 3600` | `0s` | `critical` | `paging="true"` (pages founder) |

Design invariants:

- **No extra hold:** `for: 0s` avoids shifting the 600s (10-minute) and 3600s (1-hour) thresholds that the gauge already measures from first persisted discovery (`statement_timestamp() - min(discovered_at)`).
- **Per-shard deduplication across private scrapes:** Every app host runs a `bind-loader@<shard>` unit per shard (§15), and each instance reads `public.loader_metrics(shard_id)`. Aggregating with `max by (shard)` strips volatile target labels (`instance`, `job`, `host`) so duplicate targets and repeated 15s private scrapes yield one stable alert identity per shard while taking the worst observed age across scrape skew.
- **Alertmanager inhibition:** Both rules carry `service="loader"`, `alert_group="loader_unclaimed_segments"`, and `shard`, allowing Alertmanager to inhibit `severity="warning"` when `severity="critical"` is active for the same shard without emitting a false warning resolution on escalation.

## Verification

Run real `promtool check rules --lint=all` and `promtool test rules` (uses local `promtool` if installed, otherwise a disposable pinned `prom/prometheus` v3.2.1 container):

```sh
monitoring/scripts/verify-rules.sh
```

The Ansible `monitoring` role stages the identical rule file (`infra/config/roles/monitoring/files/bind-loader-alerts.yml`, opt-in via `monitoring_prometheus_rules_enabled: false` by default). `infra/config/scripts/validate.py` enforces byte-for-byte equality between the canonical rule file and the staged Ansible copy.

## Remaining Work Without an Operations Host

The current two-server staging inventory (`infra/config/inventories/staging/hosts.yml`) contains only `staging-app-01` and `staging-data-01` and does not provision an operations host, Prometheus server, or Alertmanager daemon. Before live alerts can fire end to end:

1. **Operations host & Prometheus deployment (§15 / T11.3):** Provision Prometheus (15s scrape interval, 30d retention, `external_labels: { env: <bind_env> }`) and enable `monitoring_prometheus_rules_enabled: true` on that host so `/etc/prometheus/rules.d/bind-loader-alerts.yml` is loaded by `rule_files`.
2. **Private loader `/metrics` scrape endpoint & firewall contract:** Decide and approve how each `bind-loader@<shard>` exposes `/metrics` over private vRack (distinct per-shard `HTTP_PORT` or Envoy read-only vRack proxy route, matching `nftables` vRack ingress rule, and `bind-loader@.service.j2` port wiring) and add the `bind-loader` `scrape_configs` job on Prometheus.
3. **Alertmanager routing, inhibition, and external paging (§15 / T11.3):** Configure Alertmanager on the operations host to route `paging="true"` (`severity="critical"`) to the external phone-call paging vendor, route `paging="false"` (`severity="warning"`) to working-hours notifications, add an `inhibit_rules` entry matching `equal: [alert_group, service, shard]` (`source_matchers: [severity="critical"]`, `target_matchers: [severity="warning"]`), and wire the constant Alertmanager watchdog heartbeat.
4. **Tier-1 agent runbook command (`bind-runbook`, T11.10):** Implement the forced-command wrapper `/usr/local/bin/bind-runbook loader-oldest-unclaimed-segment --alert <id>` matching [`docs/runbooks/loader-oldest-unclaimed-segment.md`](../docs/runbooks/loader-oldest-unclaimed-segment.md).
