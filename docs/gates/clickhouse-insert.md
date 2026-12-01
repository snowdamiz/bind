# ClickHouse insert gate

**Current qualification: NOT RUN.** T0.3.5 has been recovered from Bind [#7](https://github.com/snowdamiz/bind/pull/7), commit `a89be17936deeeeb8d1efab0e93b75cf3fb116ae`. The current source-built Mesh target is `f8050490b4c5729505fa6028deaa2dd2607fb789` (upstream `main` observed on 2026-12-01). The native executable and Docker-backed assertions still need to run on the hosted lane against the recorded gitlink. Source and shell checks below are not a current gate pass.

**Historical PASS on 2026-11-26.** Mesh sent two 100,000-row blocks over HTTP to ClickHouse 26.3.72.6. Both same-token replays returned HTTP 200 and left the table at 200,000 rows. Sending block A again with a fresh token added exactly 100,000 rows.

## Run the gate

From the repository root, run with Bash, Git, a local Docker engine, `curl`, `openssl`, GNU `timeout` (or `gtimeout`), `sha256sum`, and the source-built Mesh compiler/runtime for Bind's recorded gitlink. The hosted toolchain archive contains `bin/meshc`, `lib/libmesh_rt.a`, `mesh-pin.txt` and `SHA256SUMS`. Extract it before running; use its directory, not an installed compiler on `PATH`.

```bash
set -euo pipefail
pin=$(git rev-parse HEAD:vendor/mesh)
toolchain=/absolute/path/to/extracted/mesh-toolchain
mkdir -p .build
MESH_TOOLCHAIN_DIR="$toolchain" MESH_REVISION="$pin" \
  ./evals/gates/clickhouse-insert/run.sh 2>&1 | tee .build/clickhouse-insert-receipt.log
```

For this recovery the receipt must identify Mesh `f8050490b4c5729505fa6028deaa2dd2607fb789` (or a later recorded pin for a subsequent qualification). The runner validates the artifact's checksums and pin when using `MESH_TOOLCHAIN_DIR`, checks `meshc --version` for the exact Git SHA, and links explicitly with `MESH_RT_LIB_PATH`. For a local source build without an archive manifest, omit `MESH_TOOLCHAIN_DIR`; the defaults are `.build/toolchain/bin/meshc` and `.build/toolchain/lib/libmesh_rt.a` from `scripts/build-mesh`, or set both `MESHC` and `MESH_RT_LIB_PATH` to the corresponding local files.

The runner builds `main.mpl` at `--opt-level 0` into a temporary directory and starts the exact image `clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7` with an embedded Keeper. It publishes HTTP on an ephemeral IPv4 loopback port. The compiler and Docker creation are bounded to 180 seconds each, the Mesh executable to 600 seconds, individual HTTP requests to 30 seconds, and Docker removal to 30 seconds (each process deadline has a five-second kill grace). Readiness is limited to 60 probes. On exit, including HUP/INT/TERM, the runner terminates its active command group, attempts to remove its named container and anonymous data volume, and removes the temporary build; inability to confirm cleanup fails the gate.

Keep the entire receipt log, including UTC start/end, host, Bind revision, gate source hashes, compiler/runtime hashes and version, compiled executable hash, exact requested image reference, actual Docker image ID, server version, every HTTP response/count witness and the part-log rows. A qualifying receipt ends with `PASS ClickHouse insert gate (assertions and cleanup)` and a zero runner exit code. Nonzero exits, missing assertions, or cleanup failures are not passes. Do not replace the historical measurements below with expected values for an unexecuted run.

## Historical recorded run

- Host was an Apple M5 Pro running macOS 27.0.1 (arm64). Docker 29.8.2 ran the Linux arm64 server image with digest `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`.
- `MESHC` pointed to the local `meshc 0.1.8` build from Mesh commit `61f423a8a32eff8ab929df84c10411b17e5ff088`. `SELECT version()` returned `26.3.72.6`.
- Mesh generated and sent the `TabSeparated` bodies through its `Http` client. The table uses `ReplicatedMergeTree` as in [section 6 of the plan](../plan/06-ingest-storage.md#load-units). The request sets `async_insert=0` to exercise synchronous batches. [ClickHouse 26.3 release notes](https://clickhouse.com/blog/clickhouse-release-26-03)

| After | Total rows | Block A rows | Block B rows | Distinct `rec_seq` |
| --- | ---: | ---: | ---: | ---: |
| Table creation | 0 | 0 | 0 | 0 |
| Insert A | 100,000 | 100,000 | 0 | 100,000 |
| Insert B | 200,000 | 100,000 | 100,000 | 200,000 |
| Replay A with its original token | 200,000 | 100,000 | 100,000 | 200,000 |
| Replay B with its original token | 200,000 | 100,000 | 100,000 | 200,000 |
| Insert A with a fresh token | 300,000 | 200,000 | 100,000 | 200,000 |

`system.part_log` recorded three committed 100,000-row parts and two 100,000-row attempts with `INSERT_WAS_DEDUPLICATED`. The fresh-token insert used the same body as A, so the row-count change confirms the token affected deduplication. [ClickHouse retry deduplication](https://clickhouse.com/docs/concepts/features/operations/insert/deduplicating-inserts-on-retries)

As a check on the assertion, removing the token parameter in a temporary copy kept the table at 200,000 rows for the fresh-token step. The gate exited with status 1.

This run covers immediate replays on one replica and one partition with a one-column test table. Multi-replica failover, partial writes across partitions, retention of deduplication entries over time, and production performance remain unmeasured.

## Recovery source checks (2026-12-01)

- Compared `keeper.xml` and the Mesh assertions with the archived commit. Keeper is unchanged; the Mesh program differs only in its success marker, so the shell runner can issue its final pass after cleanup. The two 100,000-row bodies, same-token replays, fresh-token control, exact count vectors and five `system.part_log` rows are retained.
- Inspected the existing audit source snapshots: `.audit/mesh-codec-stage/base/compiler/mesh-typeck/src/{builtins,infer}.rs` (staged from `f8050490`), `mesh-codegen/src/{mir/lower,codegen/intrinsics}.rs` and `website/docs/docs/stdlib/index.md` in the same snapshot. They still register and lower the `Http` request builder, timeout, redirect/response limits, query/body and send functions, expose `HttpResponse.status` and `body`, and retain the half-open range used to form exactly 100,000 rows. The existing compiler reference in `.audit/mesh-layout-stage/reference/compiler/meshc/src/main.rs` accepts a standalone source file, `--opt-level`, `--output`, and the explicit `MESH_RT_LIB_PATH` runtime override. The source-built paths, SHA manifest and Git version check match the Mesh toolchain workflow.
- Checked Bash syntax, ShellCheck and Keeper XML. Eleven temporary, mocked launcher cases (no Docker or Mesh execution) passed: success, assertion failure, missing success marker, cleanup failure, failed create after naming a container, pin/version/checksum mismatches, incomplete checksum manifest, cancellation and timeout. They verified exit propagation, scratch removal, named cleanup, command-child termination and final receipt status. These are launcher checks only, not evidence for HTTP insert deduplication.

Current execution remains pending: the retained historical receipt is not proof against the current Mesh source or current loader writer-fence protocol.
