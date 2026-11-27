# T8.1 and T8.5 historical metric reads

`History.Reader.read_metric_history` plans from a server-validated metric rule. A successful threshold or change read executes one scoped ClickHouse statement and returns the deletion epoch and sparse series for `MetricBacktest`. The statement evaluates the exact half-open windows on the replay grid, including overlaps and comparisons shifted by the rule window, one day, or seven days. Empty windows remain missing. A qualifying zero remains a measurement.

The private caller supplies the authorized organization and project, the planned watermark, and a trusted coverage function for the selected ClickHouse reader. Coverage must span the full source range, including empty intervals and every key the query can read. Its revision must detect changes to retention, late writes, visibility, and registry bindings that affect the range. Event counts from template rollups also need proof of current event classification. Active actor rollups require a settled watermark at least three minutes beyond the last horizon. No production coverage producer is wired in this change.

The reader checks the deletion journal before and after the statement. Base queries apply record exclusions through `ScopedRelation`. Rollups require an empty exclusion set. Invalid authority, a changed coverage revision or deletion epoch, and incomplete responses return errors. Breakdown instance keys are JSON arrays of hex-encoded group values in dimension order, with JSON null for a missing dimension. The history-wide group cap is 50 or the lower limit declared by the rule. An overflow returns an error. The request uses a two-second client deadline, an 8 MiB body cap, the existing read-role server limits, and rejects results over 50 million rows read.

Run the synthetic gate from the repository root. [Gate source](../../services/worker/alerts/history/fixtures/verify.py)

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/worker/alerts/history/fixtures/verify.py
```

The gate passed on macOS arm64 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`, ClickHouse `26.3.72.6`, and PostgreSQL `17.11`. It checked one ClickHouse request per readable rule, exact window membership against a separate oracle, tenant canaries, event visibility, rollup semantics, empty and zero values, and group and response limits. Held responses exercised both the deletion epoch and coverage revision fences. The gate removed its local database, ClickHouse container and volume, and temporary executable.

The 22 alert evaluator and replay tests and the existing breakdown and batched rollup ClickHouse gates also passed.
