# Durable shape clusters (T2.3.2)

## Historical evidence — November 26, 2026

The recovered T2.3.2 report at `6d544a7` / `6459afa` records a pass on
PostgreSQL 17.11 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`.
These are historical results, not results of the December 1 recovery:

- Concurrent Mesh processes grouped text variants into one cluster and created one Jobs row and one enqueue receipt. Replays kept the original count and signature. The cluster held 20 scrubbed samples after 26 distinct records.
- A sweep admitted two records after the first was 60 seconds old. A cluster with one record stayed unqueued. The `bind_loader` and `bind_worker` sessions used project RLS, and the jobs used separate project namespaces.
- A deferred PostgreSQL trigger rejected the commit after Jobs wrote its row and receipt. PostgreSQL rolled back the observation, cap charge, job, and receipt. The retry enqueued once. Later replay still skipped enqueue after the job and receipt were pruned.
- Competing services shared the rolling caps of 60 jobs per hour and 500 per 24 hours. Admission resumed when the earlier charges aged out. The paired migration rolled back and reapplied on the disposable database.
- The variable-width upgrade recovered patterns produced by the earlier binary, kept their signatures and replay receipts through database restart, and matched a different token count to the same cluster. The query returned two candidates from a service with 4,096 unrelated clusters and used both route indexes.

## Recovery — December 1, 2026

**SQL-only focused check PASS. Compiled Mesh, verifier and Jobs integration
qualification PENDING.** The restored migrations have the following original
SHA-256 digests (both pairs are byte-identical to the blobs in `6459afa`):

| Migration | Direction | SHA-256 |
| --- | --- | --- |
| `20261126223552_shape_cluster_jobs` | up | `7df2bc4260d0a847e1b8ce5da741a5647b0f1964035c249b81f1b56ae425dcd6` |
| | down | `cb907d47b08f5f0fc887ccfcf85cfe4fffdeccd58a3f3884f81e8d0fa0d236f0` |
| `20261126230100_shape_cluster_routes` | up | `607bceefcaeac75278d7034a3e77efae385862c1dac7e1d76c76c200106b5cd8` |
| | down | `289b2804fc8c5d06dfc990647ccd10a1e3400421f60cd5a90aa4b484713b2920` |

The observation receipt table is business state, not a queue. These migrations
introduce no Bind job table. The per-project advisory transaction lock
serializes receipt lookup, indexed Drain restoration, sample/count writes,
quota and admission. Admission reads the rolling window counts and the
60-second age predicate under a target-row lock; the production scalar
`admission_allowed` function decides the count/age and both cap thresholds.
The durable `enqueued_at` marker is then written before
`Jobs.enqueue_in` on that **same borrowed connection**. Any enqueue or commit
failure rolls back the observation, sample, counter, marker and Jobs changes.
The row lock also excludes resolution of that candidate while admitting it.

The spec uses infinite-period incomplete-job uniqueness, explicitly selecting
`worker` and the three argument keys `project_id`, `service_name` and
`signature`. The `shape:` request key is a SHA-256 over their compact JSON
object in the fixed historical key order. Neither mutable patterns nor samples
participate in the key. The marker remains the business authority after the
completed job and its request receipts are pruned. Whitespace-only successful
empty tokenizations retain neither a shape nor a receipt; loader sequences
are validated as canonical decimal `1..18446744073709551615` without signed
overflow. Samples are scrubbed and truncated with the shared miner's
UTF-8-safe 512-byte prefix, on both insert and update.

### Executed focused checks

On PostgreSQL **16.15** on December 1:

```text
PYTHONDONTWRITEBYTECODE=1 python3 lib/registry/cluster/tests/verify.py --sql-only
PASS original cluster migration checksums and unchanged migration replay
PASS upgraded legacy route keys, both route indexes and scoped observation receipts
PASS paired cluster migration rolls back and reapplies
PASS SQL-only cluster schema (Mesh and Jobs NOT RUN)
```

An additional targeted PostgreSQL check extracted the actual
`admit` SELECT FOR UPDATE and marker UPDATE statement strings from
`registry_cluster.mpl`. Under both `bind_loader` and `bind_worker`, a count-5
unmarked fixture returned `5|f|0|0`, the UPDATE returned its signature, a
second candidate read returned no row, and rollback left `enqueued_at`
unset. Both sessions passed. This is SQL/role evidence, not execution of the
Mesh function or Jobs. Disposable clusters were stopped and removed.

### Compiled qualification to run

The restored gate now uses the current registry `Postgres` helper with a
private loopback connection for Mesh, plus an expected-SQLSTATE assertion.
It applies only the prerequisite migration pairs, verifies their history, and
exercises the actual compiled functions, not an alternate clustering model.

- Real concurrent threshold/receipt replay and sweep races, rolling caps,
  tenant separation, historical variable-width pattern upgrade and restart.
- Empty/Unicode-whitespace inputs, invalid and maximum unsigned decimal
  sequences, and persisted Unicode sample bounds through both write branches.
- Deferred PostgreSQL commit failure injected on the actual Jobs insert:
  zero committed job/receipt, no marker, count and samples unchanged.
  Repeating the observation after removing the trigger enqueues one job.
- The real spec's request receipt replays identically across independent Mesh
  invocations. A different request key with the same selected worker/argument
  identity and a changed non-key argument returns a uniqueness conflict with
  the original job ID and effect key, not a second job.
- A disposable `Jobs.start` handler explicitly requests `retry_after`
  on attempt one and completes on attempt two. The gate checks the original
  job ID, effect key, args, retry delay and cleared lease at settlement;
  observation replay, fresh records and the due sweep do not create another
  job. After pruning the completed job and receipts, the business marker
  independently prevents another enqueue.
- [Compiled regressions](../../lib/registry/cluster/tests/decisions.test.mpl)
  exercise the actual admission, nonempty-shape, sequence, spec, codec and
  shared sample-prefix functions. [Active laws](../../lib/registry/cluster/laws/admission.law)
  cover the first two scalar decisions; new
  [M17 obligations](../../lib/registry/cluster/laws-pending/README.md) retain
  concrete laws for the String/Bytes/token spec and codec domains pending
  actual checker classification. None is claimed verified here.

No `meshc` or initialized `vendor/mesh` is available in this implementation
workspace. No installations, toolchain builds, whole-repository runs or
remote/external integrations were attempted. The current durable Jobs
qualification and miner receipts are upstream prerequisites, not substitutes
for running this cluster-specific gate.

## Reproduce the checks

Run from the repository root with PostgreSQL 17 binaries and the pinned compiler. The script starts a disposable PostgreSQL instance and initializes Jobs as `bind_migrator`. It applies the pin's `scripts/fixtures/jobs-role-grants.sql` with producer grants for `bind_loader` and `bind_worker`.

```sh
# Focused migration-only check; does not run Mesh or Jobs.
python3 lib/registry/cluster/tests/verify.py --sql-only

# Full cluster-specific gate, including meshc test for the cluster package.
MESHC_BIN="$PWD/.build/toolchain/bin/meshc" python3 lib/registry/cluster/tests/verify.py
"$PWD/.build/toolchain/bin/meshc" verify lib/registry/cluster --json
```

Set `BIND_MESH_SOURCE` if the recorded Mesh source is outside
`vendor/mesh`. Classify the pending-law files with the exact compiler using
the repository pending-law gate before claiming D20 qualification.

## Package contract

`RegistryCluster.record_unknown` takes the loader's original `rec_seq` and the text that reached Drain for an authorized project and service. The registry scrubs the text before storing a sample or a pattern. Its transaction serializes cluster selection and cap admission within the project. The cluster signature stays fixed as the Drain pattern changes.

`RegistryCluster.enqueue_due` is the entry point for a periodic sweep of an authorized project. The sweep lets quiet clusters qualify without another observation. The loader integration owns the sweep schedule. Job arguments contain the project ID, service name, and signature. The worker can use those fields to read the samples under project RLS.

The package requires a database initialized by `Jobs.migrate` and Mesh Jobs producer grants for the service roles that call it. The worker name is `structure.new-shape` in the `structure` queue, with a namespace of `bind-project-<project_id>`. No model or external integration is invoked by this package or its gate.
