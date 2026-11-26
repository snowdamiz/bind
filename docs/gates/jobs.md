# Durable Jobs soak

T0.3.7 checks M13 on Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`. The gate requires 100,000 completed jobs, a counter of exactly one for each job, and zero outstanding leases. The job handler runs in a fresh OS process on every attempt.

## Results

**Gate PASS.** All 100,000 jobs completed in 1,227.86 seconds. PostgreSQL recorded 101,004 attempts, including retries after 1,001 handler failures, two runner kills, and one attempt kill. Every counter equaled one. The queue had zero incomplete jobs and zero outstanding leases. [Full soak receipt](../../evals/gates/jobs/evidence/soak-100000.json)

**Smoke PASS.** All 200 jobs completed in 34.83 seconds, with 206 recorded attempts. Three handler failures, two runner kills, and one attempt kill all retried. Every counter equaled one and no lease remained. [Smoke receipt](../../evals/gates/jobs/evidence/smoke-200.json)

Both runs took place on 2026-11-26 on an Apple M5 Pro with 15 cores and 48 GiB of RAM, running macOS 27.0.1 on arm64 with Homebrew PostgreSQL 17.11. The smoke used a dedicated debug build of Mesh 0.1.8. The full soak used the supplied read-only debug compiler and runtime from the same Mesh revision, with eight default-queue slots and a 2,400-second time budget.

A negative control on a copy of the smoke database doubled one counter, set one job back to `retryable`, and marked a replay as an applied increment. The verifier flagged all three changes. A four-job deadline check reported two completed jobs and two outstanding leases at timeout, then stopped its isolated PostgreSQL cluster.

## Reproduce the gate

Use macOS or Linux, Python 3.10 or later, PostgreSQL 17 binaries, Rust and Cargo, LLVM 21, CMake, and the host linker. Run from the Bind checkout as a regular user. The commands below use Homebrew paths. On Linux, point the LLVM and PostgreSQL variables at the corresponding local installations.

```sh
mesh_revision=61f423a8a32eff8ab929df84c10411b17e5ff088
mesh_source="$PWD/.build/jobs-toolchain/mesh"
pg_bin="$(brew --prefix postgresql@17)/bin"
export LLVM_SYS_211_PREFIX="$(brew --prefix llvm@21)"

git init "$mesh_source"
git -C "$mesh_source" fetch --depth=1 https://github.com/snowdamiz/mesh-lang.git "$mesh_revision"
git -C "$mesh_source" checkout --detach FETCH_HEAD
(
  cd "$mesh_source" && CARGO_TARGET_DIR="$mesh_source/target" \
    CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=0 cargo build --locked -j 3 -p meshc -p mesh-rt
)

python3 evals/gates/jobs/run.py --mesh-source "$mesh_source" --profile debug --pg-bin "$pg_bin" \
  --jobs 200 --timeout 180
python3 evals/gates/jobs/run.py --mesh-source "$mesh_source" --profile debug --pg-bin "$pg_bin" \
  --jobs 100000 --concurrency 8 --timeout 2400
```

The script builds the Mesh program and starts a new PostgreSQL cluster on a loopback port with a generated password, `fsync=on`, and `synchronous_commit=on`. It stops PostgreSQL and the runners on exit. Each run keeps its `result.json`, process logs, and stopped cluster under the printed `.build/jobs/soak-*` path. Use `--concurrency` to bound the number of default-queue attempt processes. Each of the three fault queues has one slot.

The producer enqueues batches through `Jobs.enqueue`. A SQL census confirms the job, request receipt, and distinct counter counts before any worker starts. Each attempt calls one PostgreSQL function that records its attempt and increments the counter only when it inserts a new Mesh `effect_key`. PostgreSQL commits those changes together.

- Counter IDs 1 and 2 each get a dedicated runner. After each first attempt commits its increment, the script confirms the job still holds its lease and sends `SIGKILL` to the runner. Both leases must expire and both jobs must complete on the replacement runner.
- Counter ID 3 follows the same commit barrier. The script sends `SIGKILL` to the attempt process and the original runner must retry it.
- Counter ID 4 and each multiple of 100 return a failure after committing the first increment. Mesh must retry each failure.

The final SQL verifier checks every counter, job, receipt, effect key, attempt number, error reason, and lease. Each retry must use the original job ID and effect key. The second attempt must leave the counter unchanged. The script exits with a failure if any check fails or the run exceeds its time budget. A smaller workload can qualify the smoke only.
