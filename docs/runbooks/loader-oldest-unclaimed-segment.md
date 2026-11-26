# Runbook: Loader Oldest Unclaimed Segment (`loader-oldest-unclaimed-segment`)

Handles alerts from [`monitoring/prometheus/rules/loader.yml`](../../monitoring/prometheus/rules/loader.yml) for `bind_loader_oldest_unclaimed_segment_age_seconds` (§6, §15, [`services/loader/README.md`](../../services/loader/README.md)).

## Alerts Covered

| Alert | Condition | Hold | Severity | Routing (§15) |
| --- | --- | --- | --- | --- |
| `BindLoaderOldestUnclaimedSegmentAgeWarning` | `max by (shard) (bind_loader_oldest_unclaimed_segment_age_seconds{shard!=""}) >= 600` | `0s` | `warning` | Working hours / Tier-1 investigation (`paging="false"`) |
| `BindLoaderOldestUnclaimedSegmentAgePage` | `max by (shard) (bind_loader_oldest_unclaimed_segment_age_seconds{shard!=""}) >= 3600` | `0s` | `critical` | Pages founder (`paging="true"`) |

## What This Metric Measures

`GET /metrics` on `services/loader` queries `public.loader_metrics(shard_id)` in PostgreSQL:

- `bind_loader_oldest_unclaimed_segment_age_seconds{shard="<id>"}` reports `statement_timestamp() - min(discovered_at)` from `public.loader_unclaimed_segments` for that shard, or `0` when the queue is empty.
- Discovery records verified data slots (`position > stream.claimed_through` on unretired streams) via `public.loader_observe_segments`.
- Claiming a segment into `public.loader_segments` deletes the observation in the same PostgreSQL transaction (`loader_remove_claimed_observation` trigger).
- **Listing-gap behavior:** A data slot behind a gap (slot `N+1` exists while slot `N` is missing or unresolved) ages from its first persisted discovery. An object outside the observed listing has no discovery timestamp yet.
- **Difference from `bind_loader_lag_seconds`:** Lag measures watermark age (typically rising when ClickHouse writes back off or units settle slowly). Unclaimed segment age specifically means a discovered segment has not yet been assigned an ordinal / claimed.

## Permissions and Safety Boundaries (§15)

- **Tier 0 (automatic):** `systemd` (`WatchdogSec=60s` on `bind-loader@<shard>`) kills a loader that fails to confirm its lease; standby `bind-loader@<shard>` units on peer app hosts acquire the shard lease.
- **Tier 1 (ops-agent via `bind-runbook loader-oldest-unclaimed-segment --alert <id>`, max 6 runs/hour, audit-logged):**
  - Read Prometheus metrics (`bind_loader_*`, `up`), `systemd` unit status, and per-segment `journald` logs for `bind-loader@<shard>`.
  - Read PostgreSQL loader metadata tables only (`loader_shards`, `loader_streams`, `loader_unclaimed_segments`, `loader_units`, `loader_segments` metadata columns, and kill-switch state).
  - Restart a wedged `bind-loader@<shard>` unit (graceful drain via `SIGTERM`, `TimeoutStopSec=60`).
  - Toggle `loader_pause` for the shard or pause payload retirement (`loader_pause_retirement`) when needed during mitigation.
  - Post a templated status update if ingest-to-queryable SLO degrades to SEV2.
- **Tier 2 (founder approval required):** Manual R2 stream closure intervention, secret rotation, `shard_count` changes, restore or delete actions.
- **Never:**
  - **Never delete, overwrite, or add expiration lifecycle rules to objects in the R2 `segments` bucket** (§6: unloaded and quarantined payloads must be preserved; slot keys remain occupied so delayed conditional PUTs still lose).
  - **Never read customer log/event payloads** from ClickHouse or R2 objects.
  - **Never run arbitrary shell commands as `ops-agent`.**

## Triage Steps

### 1. Confirm Scope and Correlate Metrics

Identify `shard` from the firing alert labels (`shard="<id>"`), then check Prometheus:

```promql
# Per-target observations for the affected shard (detect scrape skew or 503 gaps)
bind_loader_oldest_unclaimed_segment_age_seconds{shard="<shard>"}

# Correlate watermark lag and recent settlement throughput
bind_loader_lag_seconds{shard="<shard>"}
bind_loader_completed_rows_per_second{shard="<shard>"}
```

- If `bind_loader_oldest_unclaimed_segment_age_seconds` is rising at ~1s/s while `completed_rows_per_second` is `0`, the shard is completely stalled before claim or blocked on an unsettled unit.
- If `completed_rows_per_second > 0` on other streams while unclaimed age keeps climbing at ~1s/s, one specific stream on the shard is blocked behind a slot gap.

### 2. Verify Loader Process Health and Shard Lease

On each app host running `bind-loader@<shard>`:

```sh
systemctl status "bind-loader@<shard>.service"
journalctl -u "bind-loader@<shard>.service" --since "30 minutes ago" --no-pager
```

Confirm in PostgreSQL metadata:

- One live lease holder exists for `shard_id = <shard>` in `public.loader_shards` and its lease is being confirmed (no watchdog kill loop in `journald`).
- The `loader_pause` switch for `<shard>` is not unintentionally active (in PostgreSQL or `/etc/bind/overrides.json`).
- PostgreSQL is reachable (`GET /metrics` returns HTTP `503` if the loader's DB read fails).

### 3. Identify the Blocking Stream and Cause

Inspect the oldest unclaimed observation(s) for `<shard>` alongside open stream cursors in PostgreSQL metadata (`loader_unclaimed_segments` joined to `loader_streams` on `(shard_id, gateway_id, boot_id)`):

1. **Case A — Slot gap (`min(segment_no) > claimed_through + 1`):**
   - An earlier slot is missing (for example, a gateway crashed mid-PUT or experienced a timed-out PUT before stream closure).
   - Per §6, four missed heartbeats (30s idle heartbeat interval) should trigger stream closure via a zero-byte close sentinel (`If-None-Match: *`) at `claimed_through + 1`.
   - Check `journald` for R2 listing/PUT errors, TLS/credential failures, or repeated closure retries on `(gateway_id, boot_id)`.
   - Verify whether the originating gateway process is still healthy or crashed without writing a `closed` trailer.
   - Do **not** delete objects in R2; escalate to Tier 2 (founder) if a stream closure protocol anomaly prevents retirement after R2 connectivity is confirmed healthy.

2. **Case B — Consecutive slot waiting (`min(segment_no) == claimed_through + 1`):**
   - The next claimable segment exists, so the loader is not advancing claims.
   - Check whether the shard has an unsettled load unit in `public.loader_units` (the loader works on its earliest unsettled unit before claiming the next one).
   - Check ClickHouse availability, part counts (`system.parts` / "Too many parts"), and `loader_raw_snapshots` / parser-path prerequisites (`services/loader/README.md`: a project with a populated registry requires a parser path before its unit can be pinned).
   - Check for repeated crashes on the unsettled unit (§6: after 3 crashes the loader narrows the unit to one segment and then one record to isolate a poison record).

3. **Case C — Lease contention or wedged loader process:**
   - If the unit holding the lease is wedged and not advancing (and has not yet been recycled by `WatchdogSec=60s`), restart `bind-loader@<shard>.service` (Tier 1) and verify that either the restarted unit or a peer host acquires the lease and begins claiming segments.

## Verification of Recovery

Recovery is confirmed when:

1. `max by (shard) (bind_loader_oldest_unclaimed_segment_age_seconds{shard="<shard>"})` drops to `0` (empty unclaimed queue) or drops below `600s` and continues draining to `0`.
2. `BindLoaderOldestUnclaimedSegmentAgePage` and `BindLoaderOldestUnclaimedSegmentAgeWarning` both resolve cleanly without flapping across repeated 15s scrapes.
3. `bind_loader_lag_seconds{shard="<shard>"}` trends down as newly claimed segments settle into ClickHouse.

## Escalation and Postmortem (§15)

- **10m warning (`BindLoaderOldestUnclaimedSegmentAgeWarning`):** Investigate during working hours or via Tier-1 agent triage before it reaches 1 hour.
- **1h page (`BindLoaderOldestUnclaimedSegmentAgePage`):** Pages the founder immediately. Declare SEV2 if customer data visibility is degraded, post a templated status update within 5 minutes, and follow §15 postmortem rules (encode every action item as a test, alert, lint rule, or runbook change).
