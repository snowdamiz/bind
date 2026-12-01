# PostgreSQL pool gate

Bind task [T0.3.10](../plan/21-task-breakdown.md#e03-mesh-gates-sections-6-and-18)
requires 200 concurrent transactions over TLS through the Mesh pool with zero
errors and reported latency. The task has no latency threshold.

## Recovery status

**Current gate NOT RUN.** Recovered from Bind
[#19](https://github.com/snowdamiz/bind/pull/19), exact source
[`865650238bf84c3f2a3121736ce8f568a7a74314`](https://github.com/snowdamiz/bind/tree/865650238bf84c3f2a3121736ce8f568a7a74314).
The original [Mesh fixture](https://github.com/snowdamiz/bind/blob/865650238bf84c3f2a3121736ce8f568a7a74314/evals/gates/postgres/main.mpl),
[runner](https://github.com/snowdamiz/bind/blob/865650238bf84c3f2a3121736ce8f568a7a74314/evals/gates/postgres/run.py)
and [historical receipt](https://github.com/snowdamiz/bind/blob/865650238bf84c3f2a3121736ce8f568a7a74314/docs/gates/postgres.md)
had Git blob IDs `31909c358a6694e4c7ce2ae201ca6bdd1836028e`,
`31ce0415a1dcd68a987af259ae13fa280685f964`, and
`f92a9b926c2117b4c2e2fb9f47d3e73610c8dca0` respectively.

The adapted [fixture](../../evals/gates/postgres/main.mpl) and
[runner](../../evals/gates/postgres/run.py) target Mesh upstream revision
[`f8050490b4c5729505fa6028deaa2dd2607fb789`](https://github.com/snowdamiz/mesh-lang/tree/f8050490b4c5729505fa6028deaa2dd2607fb789).
The checked-in API shapes were checked against the available pinned type-checker
and ownership source: `Pool.open(url, min, max, checkout_timeout_ms)`,
`Repo.transaction(pool, fn(borrow PgConn) -> Result<T, String>)`,
`Pg.execute`, typed actor `send` delivery status, `File.write` /
`File.rename`, `File.exists`, `Timer.sleep`, and
`Monotonic.now_nanos`. The callback preserves its success value through the
transaction. The pool probe emits a gate-owned failure prefix rather than
depending on the runtime's pool-error prefix. This is source inspection, not
a compile or runtime result. No current Mesh toolchain is present here.

## Hosted qualification (native PostgreSQL 18.7)

Run from the Bind repository root on Linux x86_64 as an unprivileged user
(except installation). Prerequisites: Python 3.11+, OpenSSL, the host linker,
and the **exact** Mesh source-built CI artifact from
[Mesh toolchain](../../.github/workflows/mesh-toolchain.yml), with the
recorded candidate gitlink at the revision below. Do not use a PATH compiler
or mix artifacts from different revisions.

The gate requires native PostgreSQL **18.7** (`server_version_num=180007`),
not the runner's system PostgreSQL or an unpinned `18` package. On Ubuntu
24.04 hosted CI with the PGDG repository not yet configured, prepare it as
follows. The package versions must resolve to 18.7 from signed PGDG metadata;
if that exact release is unavailable, stop rather than substituting a newer
or older server.

```bash
set -euo pipefail
curl -fsSL --retry 3 https://www.postgresql.org/media/keys/ACCC4CF8.asc \
  -o "$RUNNER_TEMP/pgdg.asc"
fingerprint=$(gpg --batch --show-keys --with-colons "$RUNNER_TEMP/pgdg.asc" |
  awk -F: '$1=="pub"{primary=1;next} $1=="fpr" && primary{print $10;primary=0}')
test "$fingerprint" = B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8
sudo install -m 644 "$RUNNER_TEMP/pgdg.asc" /usr/share/keyrings/bind-pgdg.asc
echo 'deb [signed-by=/usr/share/keyrings/bind-pgdg.asc] https://apt.postgresql.org/pub/repos/apt noble-pgdg main' |
  sudo tee /etc/apt/sources.list.d/bind-pgdg.list >/dev/null
sudo apt-get update
pg_pkg=$(apt-cache madison postgresql-18 |
  awk '$3 ~ /^18[.]7-.*[.]pgdg24[.]04/ && !found {print $3; found=1}')
test -n "$pg_pkg"
sudo apt-get install -y --no-install-recommends \
  "postgresql-18=$pg_pkg" "postgresql-client-18=$pg_pkg"
/usr/lib/postgresql/18/bin/postgres --version | grep -E '^postgres [(]PostgreSQL[)] 18[.]7([[:space:]]|$)'
```

Download the exact artifact produced by the trusted toolchain job to
`$RUNNER_TEMP/mesh-toolchain-f8050490b4c5729505fa6028deaa2dd2607fb789-linux-x86_64.tar.gz`
and run:

```bash
set -euo pipefail
mesh_revision=f8050490b4c5729505fa6028deaa2dd2607fb789
test "$(git rev-parse HEAD:vendor/mesh)" = "$mesh_revision"
archive="$RUNNER_TEMP/mesh-toolchain-$mesh_revision-linux-x86_64.tar.gz"
mesh_artifact="$RUNNER_TEMP/mesh-postgres-$mesh_revision"
mkdir "$mesh_artifact"
tar -xzf "$archive" -C "$mesh_artifact"
(cd "$mesh_artifact"; sha256sum -c SHA256SUMS)
python3 -B evals/gates/postgres/run.py \
  --mesh-artifact "$mesh_artifact" --mesh-revision "$mesh_revision" \
  --pg-bin /usr/lib/postgresql/18/bin \
  --receipt .build/postgres/result.json
```

Run on a fresh hosted checkout, or use a new receipt filename for repeated
runs. The runner independently verifies the artifact manifest, its exact
source pin and the compiler's embedded Git revision, and supplies that same
artifact's `lib/libmesh_rt.a` as `MESH_RT_LIB_PATH` to compile the fixture
at `--opt-level 2`. The gate starts and stops its own native cluster, using
a private Unix socket for administration and an ephemeral IPv4 loopback
port for TLS workload traffic. It generates a private CA, a server certificate
valid for `127.0.0.1`, unrelated CA and random passwords. No production database
or external credentials are used.

The JSON receipt at **`.build/postgres/result.json`** is created even on a
gate failure (provided the receipt destination is writable and new). Retain
it as the hosted qualification artifact, together with the job log and
identity of the source toolchain artifact. It records the source revision,
exact local artifact path, toolchain manifest and file digests, compiler
version, gate source and executable digests, PostgreSQL version and settings,
TLS probe outcomes, the independent pre-commit census, all 200 transaction
receipts, exact post-commit row observation, latency percentiles and status.
Only a successful run of the entire current gate may mark T0.3.10 complete.
For a newer D19 pin, obtain the corresponding exact source-built artifact
and pass its full revision instead; do not reuse this run's eventual receipt.

## What the gate checks

Mesh opens a pool of 200 connections with `sslmode=verify-full`. PostgreSQL
requires TLS and SCRAM-SHA-256 for the workload role. A valid TLS pool probe
must succeed; separate pool probes must reject an unrelated CA, a wrong
server name, a wrong password, and plaintext, for the corresponding reason.
The runner also checks the server's SCRAM verifier and durable commit settings.

Each of 200 Mesh actors inserts a unique ID inside `Repo.transaction` and
waits before commit. After receiving all 200 ready messages, the Mesh
coordinator writes an atomic ready marker and waits for the host. A separate
native `psql` session queries `pg_stat_activity` joined to `pg_stat_ssl`.
It must see exactly 200 workload backends, 200 open transactions, 200 TLS
sessions, 200 distinct write transaction IDs, and zero visible rows.
Only after the independent census matches may the host create the release
marker and the coordinator release the workers. Every actor must return a
successful commit receipt; the driver rejects duplicates, missing IDs or
invalid timings. The final independent `psql` query requires a count of
exactly 200 rows and the exact ordered set of IDs 1 through 200.

Latency starts at the call to `Repo.transaction` and ends after commit and
pool check-in. The runner reports the full duration and the duration after
subtracting the wait from insert completion to receipt of the release signal.
Both measurements use the same 200 transactions and exclude pool warmup.
The report uses nearest-rank percentiles.

## Focused recovery checks (2026-12-01)

- Python syntax parse and CLI help passed. Focused Python-only assertions
  accepted exactly 200 synthetic receipts and rejected missing, duplicate or
  out-of-range IDs and invalid timings. All five altered pre-commit census
  fields were rejected; nearest-rank percentile calculation matched the
  expected results. A synthetic toolchain manifest passed the exact-pin and
  digest checks; changing the requested pin or runtime bytes was rejected.
  The CLI refused the PG16 executable before attempting to compile,
  preserved the failure receipt with the artifact identity, and refused to
  overwrite that receipt.
  These checks used the Python driver and imported runner functions, not a
  compiled Mesh executable.
- A disposable real PostgreSQL **16.15** cluster was rejected by the gate's
  required 18.7 version check (`server_version_num=160015`) and stopped.
  In a second independent PG16 cluster, the same native cluster setup,
  certificates, HBA rules, database schema and observation SQL were exercised
  with two held libpq transactions. The independent census was
  `backends=2 transactions=2 tls=2 write_xids=2 visible_rows=0`, which failed
  the 200-transaction acceptance check as required. All four TLS/authentication
  controls failed with their expected libpq reason. After committing these
  two transactions the count was 2 and exact-IDs check was false; seeding the
  remaining IDs directly in SQL made it `count=200, exact_ids=true`.
  Changing ID 200 to 201 left the count at 200 but made exact-IDs false.
  Both real local clusters were stopped and removed. These are focused
  server-side SQL/TLS checks, **not** a 200-concurrent-transaction run.
- No Mesh compiler/runtime was available in this checkout, and the local
  PostgreSQL is 16.15, not 18.7. Per the recovery task, the native Mesh build
  and full gate are deferred to hosted qualification with the invocation above.
  No local installs, Git staging, worktree creation, or remote changes were made.

## Historical measured run (November 26, 2026)

The run took place on November 26, 2026, on an Apple M5 Pro with 15 cores, 48 GiB of RAM, and macOS 27.0.1. PostgreSQL 18.7 ran in an ARM64 Docker Desktop container using image digest `sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328`.

The compiler and runtime were built from Mesh revision `61f423a8a32eff8ab929df84c10411b17e5ff088` with `cargo build --locked --offline -j 4 -p meshc -p mesh-rt`, Rust 1.99.0, LLVM 21.1.8, and `CARGO_PROFILE_DEV_DEBUG=0`. The gate executable used `meshc build --opt-level 2` and linked the development-profile runtime.

**Historical PASS (not a current-pin qualification).** PostgreSQL observed 200 open transactions, 200 TLS sessions, 200 distinct write transaction IDs, and zero visible rows before release. All 200 transactions committed with zero errors. PostgreSQL stored exactly IDs 1 through 200. All four authentication controls rejected the connection as expected.

| Transaction latency | P50 | P95 | P99 | Max |
| --- | ---: | ---: | ---: | ---: |
| Including barrier | 436.703 ms | 490.425 ms | 504.504 ms | 513.272 ms |
| Excluding barrier | 33.115 ms | 82.187 ms | 137.775 ms | 162.005 ms |

The host's one-minute load average was 246.00 at the start and 276.10 at the end. The latencies describe one local run under that load with a single simultaneous wave and one insert per transaction.
