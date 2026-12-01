# Durable Jobs soak

T0.3.7 checks M13, M16 and [D22](../plan.md#decisions). The gate requires 100,000 completed fault-soak jobs, a counter of exactly one for each job, zero outstanding leases, and passing integration assertions for every Jobs feature Bind uses. The original soak handler runs in a fresh OS process on every attempt. The added feature lane exercises both execution modes in a separate namespace.

## Historical results (M13 fault soak)

**Historical fault soak PASS.** All 100,000 jobs completed in 1,227.86 seconds. PostgreSQL recorded 101,004 attempts, including retries after 1,001 handler failures, two runner kills, and one attempt kill. Every counter equaled one. The queue had zero incomplete jobs and zero outstanding leases. [Full soak receipt](../../evals/gates/jobs/evidence/soak-100000.json)

**Historical smoke PASS.** All 200 jobs completed in 34.83 seconds, with 206 recorded attempts. Three handler failures, two runner kills, and one attempt kill all retried. Every counter equaled one and no lease remained. [Smoke receipt](../../evals/gates/jobs/evidence/smoke-200.json)

Both runs took place on 2026-11-26 on an Apple M5 Pro with 15 cores and 48 GiB of RAM, running macOS 27.0.1 on arm64 with Homebrew PostgreSQL 17.11, at Mesh revision `61f423a8a32eff8ab929df84c10411b17e5ff088`. The smoke used a dedicated debug build of Mesh 0.1.8. The full soak used the supplied read-only debug compiler and runtime from the same Mesh revision, with eight default-queue slots and a 2,400-second time budget.

A negative control on a copy of the smoke database doubled one counter, set one job back to `retryable`, and marked a replay as an applied increment. The verifier flagged all three changes. A four-job deadline check reported two completed jobs and two outstanding leases at timeout, then stopped its isolated PostgreSQL cluster.

## Expanded D22/M16 coverage (implementation, execution pending)

**Expanded gate NOT RUN.** The new lane targets Mesh upstream `main` as observed on 2026-12-01, revision [`f8050490b4c5729505fa6028deaa2dd2607fb789`](https://github.com/snowdamiz/mesh-lang/tree/f8050490b4c5729505fa6028deaa2dd2607fb789). Its calls were checked against the upstream [compiled Jobs fixture](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/tests/e2e/durable_jobs/main.mpl), [runner](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/mesh-rt/src/jobs/runner.rs), [store tests](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/mesh-rt/src/jobs/store_tests.rs) and [cron implementation](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/mesh-rt/src/jobs/cron.rs). Neither the historical receipts nor the focused checks below qualify the expanded gate or M16 on current Mesh.

The [Mesh feature fixture](../../evals/gates/jobs/feature_mesh/main.mpl) uses the public Jobs APIs; the [Python driver](../../evals/gates/jobs/features.py) independently observes committed PostgreSQL rows, process identities, runner status and public event batches. Each row below is an integration assertion to be executed, not a reported result:

| Feature | Required outcome |
| --- | --- |
| `Jobs.enqueue_in` | Stage a business insert and enqueue in the same `Repo.transaction`. An independent SQL connection sees neither before commit. Force rollback after receiving an inserted receipt; observe zero jobs, receipts, business rows, attempts and notification scans attributable to the transaction. A second transaction commits both writes. |
| `unique` | Two submissions with different labels but identical selected uniqueness keys return the original job ID and effect key; the second receipt has `conflict: true`, `inserted: false`. Original args are retained, one job runs. |
| `request_key` | Identical replay returns the exact original receipt. A changed spec with the same key must return the specific binding error, leave the original args intact and create no job. |
| `timeout_ms: 150000` (M16) | A fresh-process handler actually sleeps 70 seconds; its job stores 150,000 ms, completes on its only allowed attempt without errors, and the database and event stream report a duration over 60 seconds and below 150 seconds. This tests survival past the old default, not the precise 150-second cutoff. |
| `retry_after` | Return a 4-second explicit retry delay different from the 100 ms configured backoff. Observe the retryable row and its exact due time relative to the error timestamp; complete on attempt 2 at or after the due time with the same effect key. |
| `snooze` | Return a 4-second snooze with `max_attempts: 1`. Observe a scheduled row with refunded attempt, `metadata.snoozed: 1`, no error, and an unchanged attempt budget; the second invocation is also numbered 1 and completes at or after the due time. |
| Cron | Configure and assert a durable two-slot queue as well as the runner's local cap, register a UTC `* * * * *` schedule with `Jobs.control`, list it, let the real scheduler produce two consecutive minute-aligned occurrences, remove the schedule, and verify both jobs complete once with distinct identities and two reported cron maintenance completions; the first executes alongside the long timeout handler. No direct cursor or due-time edits. |
| `listen: true` | Wait for an idle subscription scan with a 60-second fallback poll. Publish wakeups transactionally with `SET LOCAL mesh_jobs.publish_wakeups = on`. A rollback must not increment notification scans; a commit must trigger a notification scan and claim before any fallback scan or reconnect. |
| Both execution modes | Observe a real `--mesh-internal-job-attempt-v1` child while the long fresh-process attempt runs. In `trusted_shared_process`, hold a handler after its effect commits, verify no attempt child exists and observe its output in the parent runner's stdout. |
| `Jobs.read_events` | Drain public event batches during execution and after join for both modes. Require a closed stream, zero drops, lifecycle events, matching job and distinct invocation IDs, ordered starts and committed settlements (including retryable and scheduled), and numeric queue/handler timings. |

The [feature verifier](../../evals/gates/jobs/feature_verify.sql) requires exactly eight completed jobs (including the two cron occurrences), eight counters of one, eight effect keys, ten invocations (the retry and snooze each invoke twice), exactly the two expected request receipts, only the committed business row, zero remaining schedules, and zero outstanding leases. Each repeated invocation must preserve the original effect key without applying a second increment. The feature lane is isolated in `bind_features`; it runs only after the original `bind_soak` verifier finishes when both lanes are selected.

### Focused checks on 2026-12-01

- **Python verifier tests PASS (17 tests):** `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s evals/gates/jobs -p 'test_*.py' -v`. Synthetic event and attempt records test missing settlements, changed effect keys, repeated effects, early attempts, event drops and other negative cases. Mocked runner tests verify only the combined 100k run can emit a full PASS and feature failure invalidates the soak's success.
- **SQL-only fixture check PASS:** Loaded the current upstream `schema.sql` and `cron_schema.sql` plus the feature schema into a disposable PostgreSQL 16 cluster. On one synthetic completed row, invoking the feature recorder twice produced one counter, one effect, two invocations, no violations, no incomplete job and no lease. A negative control doubled the counter, corrupted the effect key and set the row to executing with a lease; the final SQL verifier reported one counter violation, two effect violations, one incomplete job and one lease. The cluster was stopped and removed. This did not execute a Mesh handler or Jobs runner.
- **Integration execution blocked:** No Mesh compiler/runtime or initialized Mesh submodule was available in this checkout. The required `t3 fork-exec -- true` availability probe exited 75: the chat's cloud environment does not support forks. No build, new Jobs smoke, 100,000-job rerun, or feature execution was attempted. Retain the historical receipts unchanged; attach a real expanded `result.json` before marking T0.3.7 complete.

## Reproduce the gate

Use macOS or Linux, Python 3.10 or later, PostgreSQL 17 binaries, Rust and Cargo, LLVM 21, CMake, and the host linker. Run from the Bind checkout as a regular user. The commands below use Homebrew paths. On Linux, point the LLVM and PostgreSQL variables at the corresponding local installations.

```sh
mesh_revision=f8050490b4c5729505fa6028deaa2dd2607fb789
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

# Fastest independent qualification of the newly added feature lane.
python3 evals/gates/jobs/run.py --mesh-source "$mesh_source" --mesh-revision "$mesh_revision" \
  --profile debug --pg-bin "$pg_bin" --lane features --timeout 300
# Combined smoke and full gate; both lanes on the same compiler/runtime.
python3 evals/gates/jobs/run.py --mesh-source "$mesh_source" --mesh-revision "$mesh_revision" \
  --profile debug --pg-bin "$pg_bin" --jobs 200 --timeout 360
python3 evals/gates/jobs/run.py --mesh-source "$mesh_source" --mesh-revision "$mesh_revision" \
  --profile debug --pg-bin "$pg_bin" --jobs 100000 --concurrency 8 --timeout 2700
```

For a subsequent D19 qualification use the exact newer upstream main SHA as `mesh_revision`, build it, and pass it with `--mesh-revision`. The driver requires that exact clean source revision and verifies the current compiler's embedded revision. To replay only the historical fault soak, use revision `61f423a8a32eff8ab929df84c10411b17e5ff088` in the build commands and pass `--lane soak --mesh-revision "$mesh_revision"` to the driver. The historical compiler predates the embedded revision check.

The script builds the selected Mesh programs and starts a new PostgreSQL cluster on a loopback port with a generated password, `fsync=on`, and `synchronous_commit=on`. It stops PostgreSQL and the runners on exit. Each run keeps its `result.json`, process logs, feature status/event files, and stopped cluster under the printed `.build/jobs/soak-*` path. Use `--concurrency` to bound the number of default-queue attempt processes. Each of the three fault queues has one slot. The default `--lane all` requires both the original soak and the feature verifier; only a 100,000-job combined run can emit an unqualified `PASS`. Standalone lanes and smaller workloads produce explicitly scoped results.

## Original fault-soak mechanics

The producer enqueues batches through `Jobs.enqueue`. A SQL census confirms the job, request receipt, and distinct counter counts before any worker starts. Each attempt calls one PostgreSQL function that records its attempt and increments the counter only when it inserts a new Mesh `effect_key`. PostgreSQL commits those changes together.

- Counter IDs 1 and 2 each get a dedicated runner. After each first attempt commits its increment, the script confirms the job still holds its lease and sends `SIGKILL` to the runner. Both leases must expire and both jobs must complete on the replacement runner.
- Counter ID 3 follows the same commit barrier. The script sends `SIGKILL` to the attempt process and the original runner must retry it.
- Counter ID 4 and each multiple of 100 return a failure after committing the first increment. Mesh must retry each failure.

The final SQL verifier checks every counter, job, receipt, effect key, attempt number, error reason, and lease. Each retry must use the original job ID and effect key. The second attempt must leave the counter unchanged. The script exits with a failure if any check fails or the run exceeds its time budget. A smaller workload can qualify the smoke only.
