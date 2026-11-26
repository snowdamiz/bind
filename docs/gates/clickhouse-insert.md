# ClickHouse insert gate

**PASS on 2026-11-26.** Mesh sent two 100,000-row blocks over HTTP to ClickHouse 26.3.72.6. Both same-token replays returned HTTP 200 and left the table at 200,000 rows. Sending block A again with a fresh token added exactly 100,000 rows.

## Run the gate

From the repository root, run the gate with Bash, a local Docker engine, `curl`, `openssl`, and the candidate Mesh compiler and runtime. If the candidate `meshc` is on `PATH`, omit the `MESHC` assignment.

```sh
MESHC=/path/to/candidate/meshc ./evals/gates/clickhouse-insert/run.sh
```

The runner builds into a temporary directory and starts `clickhouse/clickhouse-server:26.3.72.6` with an embedded Keeper. It publishes HTTP on an ephemeral loopback port and removes the container, its anonymous data volume, and the temporary build on exit. The gate exits nonzero if any response, row count, or part log outcome differs from the expected result.

## Recorded run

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
