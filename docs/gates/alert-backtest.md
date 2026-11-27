# T8.1 and T8.5 metric backtest replay

`MetricBacktest.plan_metric_backtest` accepts a server-validated `MetricRuleSource`, the query shape, incident grouping, and a fixed clock and shard watermark. It returns one historical series request for threshold and change rules. Missing or stale watermarks return an unavailable result. Anomaly, absence, ingestion stopped, and quota return an unsupported result because they require historical baselines, activity, lateness, or usage evidence. Event rules are outside the metric decoder's contract. [Replay module](../../services/worker/alerts/metric_backtest.mpl)

The last horizon is the earlier of the delayed clock and the watermark, rounded down to the minute. The replay starts healthy and steps one rule cadence at a time over the preceding 14 days, excluding the lower endpoint and including the last horizon. Each value represents the half-open window `[horizon - window, horizon)`. Change rules require the same window shifted by the planned offset. `source_range` includes any earlier data those reads require.

`replay_metric_backtest` accepts one complete authorized result with at most 50 distinct breakdown keys, or the empty instance key for a scalar. Windows within a series must be strictly ordered and on the planned grid. An omitted window or absent value supplies `NoRows`. A numeric zero remains a measurement. A change observation requires both values.

The replay uses the native evaluator for pending, firing, recovery, and per-instance flaps. Incident openings follow persisted fingerprint semantics. The last firing instance resolves a fingerprint, and a firing within 30 minutes of resolution reopens it, including at the endpoint. At a shared horizon the replay joins new firings before applying recoveries, then uses instance key order to break ties. The live store can record a resolve and reopen at the same horizon when recovery arrives first. That ordering leaves the opening count unchanged. [Incident contract](../../services/worker/alerts/incidents/README.md)

The outcome includes ordered openings, reopening and resolution counts, and the number of usable observations and evaluated slots. The editor warns above 10 openings. An agent suggestion requires a completed backtest with at most 3 openings. The replay uses in-memory state and issues zero reads, writes, and notifications. [Noise control and suggestion policy](../plan/12-alerts.md#noise-control-and-alert-quality-metrics)

The parent integration owns project authorization, deletion exclusions, historical query compilation, and the save, preview, and suggestion callers. The query must supply exact aggregates for overlapping or shifted windows where requested. It must preserve empty results and report partial, truncated, or failed reads before calling the replay. The estimate uses the available historical snapshot and a fixed cadence grid. It cannot reconstruct historical watermark stalls, scheduler skips, late arrivals, or prior live incident state.

## Verification

The pinned Mesh compiler and runtime from `61f423a8a32eff8ab929df84c10411b17e5ff088` passed all 22 alert tests on macOS arm64. Nine replay tests cover the time and watermark boundaries, no-data policy, change offsets, grouping and flaps, the policy cutoffs, and rejected inputs. A path-dependent consumer replayed 50 sparse series at one-minute cadence and found one grouped opening. Formatter, linter, and track ownership checks passed. [Replay tests](../../services/worker/alerts/tests/metric_backtest.test.mpl)

```sh
MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  MESH_TEST_RT_LIB_PATH=/path/to/libmesh_test_rt.a \
  /path/to/meshc test services/worker/alerts
/path/to/meshc fmt --check services/worker/alerts
/path/to/meshc lint services/worker/alerts
node scripts/check-track-ownership.mjs --base 065d7a1 --head HEAD
```
