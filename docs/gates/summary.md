# Foundation gate results

The Mesh checks use revision `61f423a8a32eff8ab929df84c10411b17e5ff088`.

| Task | Result | Evidence and remaining check |
| --- | --- | --- |
| T0.3.1 Gateway throughput | Pending | Measure both gzip request handling and grouped acknowledgements behind Envoy. |
| T0.3.2 Loader matching | Inconclusive | All five Mac runs matched the expected output. The host was heavily contended. Run on native Linux x86-64 before deciding whether to build `mesh-logkernel`. [Loader gate](loader.md) |
| T0.3.4 R2 | MinIO smoke passed | A second Mesh process saw all 12 objects in its first listing after each PUT. GET verified every byte. The same-slot closure and delayed-PUT controls passed on MinIO. Run these checks against a US-jurisdiction R2 test bucket. [Object-store gate](../../evals/gates/objectstore/README.md) · [Stream closure](../../evals/gates/stream-fence/README.md) |
| T0.3.5 ClickHouse insert replay | Local pass | Same-token replays left the single-replica table at 200,000 rows. A fresh token raised it to 300,000 rows. [Insert gate](clickhouse-insert.md) |
| T0.3.6 Native package | Local pass | Six zstd tests passed on macOS arm64 and in Linux x86-64 Docker. Hosted CI remains open. [Native codec](../../native/mesh-codec/README.md) |
| T0.3.7 Durable Jobs soak | Local pass | All 100,000 jobs completed with one effect each and no outstanding leases after injected failures and worker kills. [Jobs gate](jobs.md) |
| T0.3.8 ClickHouse storage | Pending | Complete the 100 GB workload and record compression and tenant-policy results. |
| T0.3.9 ClickHouse backups | MinIO pass | Full and incremental restores matched row counts and content hashes on an empty node. Run the multi-GB backup and restore against the US-jurisdiction R2 endpoint. [Backup gate](backup.md) |
| T0.3.10 PostgreSQL TLS pool | Local pass | PostgreSQL saw 200 concurrent TLS write transactions. All committed and the application observed zero errors. [PostgreSQL gate](postgres.md) |
| T0.3.11 WebSocket | Local pass | The original 1,000 connections received 600 frames each through Envoy with zero drops or sequence errors. [WebSocket gate](websocket.md) |
| T0.3.12 Cold volume | Pending | Run the R2 move, merge, read, delete, and restore checks before choosing a cold store. |

The loader protocol model passed one million schedules, 26 named cases, and 16 negative controls after the oracle fix for log expiry during backfill. Named cases cover some fencing, partial-write, and rollup races that the random profiles omit. Production qualification still needs live R2 stream closure and the real loader's ClickHouse write and recovery path. [Loader protocol evaluation](../../evals/loader-protocol/README.md)
