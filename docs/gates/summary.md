# Foundation gate results

The Mesh checks use revision `61f423a8a32eff8ab929df84c10411b17e5ff088`.

| Task | Result | Evidence and remaining check |
| --- | --- | --- |
| T0.3.1 Gateway throughput | Local functional smoke passed | All 48 gzip replies through Envoy matched the input receipts. The dedicated Linux throughput runs and burst checks through Envoy remain open. [Gateway gate](gateway.md) |
| T0.3.2 Loader matching | Inconclusive | All five Mac runs matched the expected output. The host was heavily contended. Run on native Linux x86-64 before deciding whether to build `mesh-logkernel`. [Loader gate](loader.md) |
| T0.3.4 R2 | MinIO smoke passed | A second Mesh process saw all 12 objects in its first listing after each PUT. GET verified every byte. The same-slot closure and delayed-PUT controls passed on MinIO. Run these checks against a US-jurisdiction R2 test bucket. [Object-store gate](../../evals/gates/objectstore/README.md) · [Stream closure](../../evals/gates/stream-fence/README.md) |
| T0.3.5 ClickHouse insert replay | Local pass | Same-token replays left the single-replica table at 200,000 rows. A fresh token raised it to 300,000 rows. [Insert gate](clickhouse-insert.md) |
| T0.3.6 Native package | Local pass | Six zstd tests passed on macOS arm64 and in Linux x86-64 Docker. Hosted CI remains open. [Native codec](../../native/mesh-codec/README.md) |
| T0.3.7 Durable Jobs soak | Local pass | All 100,000 jobs completed with one effect each and no outstanding leases after injected failures and worker kills. [Jobs gate](jobs.md) |
| T0.3.8 ClickHouse storage | Scaled local pass | The 1.516 GB run measured compression, TTL, text search, slot queries, and tenant policies. The 100 GB run remains open. [Storage gate](storage.md) |
| T0.3.9 ClickHouse backups | MinIO pass | Full and incremental restores matched row counts and content hashes on an empty node. Run the multi-GB backup and restore against the US-jurisdiction R2 endpoint. [Backup gate](backup.md) |
| T0.3.10 PostgreSQL TLS pool | Local pass | PostgreSQL saw 200 concurrent TLS write transactions. All committed and the application observed zero errors. [PostgreSQL gate](postgres.md) |
| T0.3.11 WebSocket | Local pass | The original 1,000 connections received 600 frames each through Envoy with zero drops or sequence errors. [WebSocket gate](websocket.md) |
| T0.3.12 Cold volume | Pending | Run the R2 move, merge, read, delete, and restore checks before choosing a cold store. |

## P1 integration checks

- The compiled gateway and loader exchanged stream registration with PostgreSQL 17.11. The gateway acknowledged batches after immutable MinIO writes, verified a committed write after losing its reply, and returned `503` during a sustained storage outage. The fixture checked the 350-request and 8 MB limits, 30-second heartbeat, and close trailers on shutdown. [Gateway integration test](../../services/gateway/README.md)
- On clean PostgreSQL 18.7 and ClickHouse 26.3.72.6 volumes, `make migrate` applied 11 PostgreSQL migrations and 28 ClickHouse migrations. Repeating it left both histories unchanged. All 14 tenant-isolation checks passed on the migrated ClickHouse schema. [Migration commands](../../scripts/migrate.md) · [Tenant-isolation check](../../evals/storage/witness_01_tenant_isolation.py)
- PostgreSQL 18.7, two ClickHouse 26.3.72.6 replicas, and Keeper passed the loader write-admission harness. The successor waited for the predecessor's terminal evidence, read from the write replica while its peer lagged, and finished with each of the 40 expected `rec_seq` values once in each table. The harness also exercised token expiry and credential revocation across a replica restart. The compiled loader still needs this write and recovery path. [Loader write-admission harness](../../evals/gates/load-write-fence/README.md)
- The loader protocol model passed one million schedules, 26 named cases, and 16 negative controls after the oracle fix for log expiry during backfill. Named cases cover some fencing, partial-write, and rollup races that the random profiles omit. Stream closure still needs a live R2 check. [Loader protocol evaluation](../../evals/loader-protocol/README.md)
