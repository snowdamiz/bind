# PostgreSQL pool gate

Bind task [T0.3.10](../plan/21-task-breakdown.md#e03-mesh-gates-sections-6-and-18) requires 200 concurrent transactions over TLS through the Mesh pool with zero errors. The task has no latency threshold.

## Run the gate

From the Bind repository root, run the following command with a Mesh compiler and runtime built from `61f423a8a32eff8ab929df84c10411b17e5ff088`.

```sh
MESH_RT_LIB_PATH=/path/to/pinned/target/debug/libmesh_rt.a \
  python3 evals/gates/postgres/run.py --meshc /path/to/pinned/target/debug/meshc
```

The runner uses Python 3, OpenSSL, and Docker with the `postgres:18` image already available locally. Use `--image` to select another local PostgreSQL 18 image. The runner generates a private CA, a server certificate for `127.0.0.1`, and random passwords. It starts a fresh PostgreSQL container on a random loopback port and removes the container, its database volume, and the temporary files on exit.

## What the gate checks

Mesh opens a pool of 200 connections with `sslmode=verify-full`. PostgreSQL requires TLS and SCRAM-SHA-256 for the workload role. Separate pool probes must reject an unrelated CA, a wrong server name, a wrong password, and plaintext.

Each of 200 Mesh actors inserts a unique ID inside `Repo.transaction` and waits before commit. While all workers wait, a separate connection checks `pg_stat_activity` and `pg_stat_ssl`. It must see 200 open transactions, 200 TLS sessions, and 200 distinct write transaction IDs. The table must still be empty to that connection. The coordinator then releases the workers. The runner checks every commit receipt and independently confirms that PostgreSQL stored exactly one row for each ID from 1 through 200.

Latency starts at the call to `Repo.transaction` and ends after commit and pool check-in. The runner reports the full duration and the duration after subtracting the wait from insert completion to receipt of the release signal. Both measurements use the same 200 transactions and exclude pool warmup. The report uses nearest-rank percentiles.

## Measured run

The run took place on November 26, 2026, on an Apple M5 Pro with 15 cores, 48 GiB of RAM, and macOS 27.0.1. PostgreSQL 18.7 ran in an ARM64 Docker Desktop container using image digest `sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328`.

The compiler and runtime were built from the pinned Mesh source with `cargo build --locked --offline -j 4 -p meshc -p mesh-rt`, Rust 1.99.0, LLVM 21.1.8, and `CARGO_PROFILE_DEV_DEBUG=0`. The gate executable used `meshc build --opt-level 2` and linked the development-profile runtime.

**PASS.** PostgreSQL observed 200 open transactions, 200 TLS sessions, 200 distinct write transaction IDs, and zero visible rows before release. All 200 transactions committed with zero errors. PostgreSQL stored exactly IDs 1 through 200. All four authentication controls rejected the connection as expected.

| Transaction latency | P50 | P95 | P99 | Max |
| --- | ---: | ---: | ---: | ---: |
| Including barrier | 436.703 ms | 490.425 ms | 504.504 ms | 513.272 ms |
| Excluding barrier | 33.115 ms | 82.187 ms | 137.775 ms | 162.005 ms |

The host's one-minute load average was 246.00 at the start and 276.10 at the end. The latencies describe one local run under that load with a single simultaneous wave and one insert per transaction.
