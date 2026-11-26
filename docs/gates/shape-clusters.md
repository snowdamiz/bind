# Durable shape clusters

T2.3.2 passed on PostgreSQL 17.11 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`.

- Concurrent Mesh processes grouped text variants into one cluster and created one Jobs row and one enqueue receipt. Replays kept the original count and signature. The cluster held 20 scrubbed samples after 26 distinct records.
- A sweep admitted two records after the first was 60 seconds old. A cluster with one record stayed unqueued. The `bind_loader` and `bind_worker` sessions used project RLS, and the jobs used separate project namespaces.
- A deferred PostgreSQL trigger rejected the commit after Jobs wrote its row and receipt. PostgreSQL rolled back the observation, cap charge, job, and receipt. The retry enqueued once. Later replay still skipped enqueue after the job and receipt were pruned.
- Competing services shared the rolling caps of 60 jobs per hour and 500 per 24 hours. Admission resumed when the earlier charges aged out. The paired migration rolled back and reapplied on the disposable database.
- The variable-width upgrade recovered patterns produced by the earlier binary, kept their signatures and replay receipts through database restart, and matched a different token count to the same cluster. The query returned two candidates from a service with 4,096 unrelated clusters and used both route indexes.

## Reproduce the checks

Run from the repository root with PostgreSQL 17 binaries and the pinned compiler. The script starts a disposable PostgreSQL instance and initializes Jobs as `bind_migrator`. It applies the pin's `scripts/fixtures/jobs-role-grants.sql` with producer grants for `bind_loader` and `bind_worker`.

```sh
MESHC_BIN="$PWD/.build/toolchain/bin/meshc" python3 lib/registry/cluster/tests/verify.py
python3 db/tests/migrations/registry/verify.py
"$PWD/.build/toolchain/bin/meshc" test lib/miner
```

## Package contract

`RegistryCluster.record_unknown` takes the loader's original `rec_seq` and the text that reached Drain for an authorized project and service. The registry scrubs the text before storing a sample or a pattern. Its transaction serializes cluster selection and cap admission within the project. The cluster signature stays fixed as the Drain pattern changes.

`RegistryCluster.enqueue_due` is the entry point for a periodic sweep of an authorized project. The sweep lets quiet clusters qualify without another observation. The loader integration owns the sweep schedule. Job arguments contain the project ID, service name, and signature. The worker can use those fields to read the samples under project RLS.

The package requires a database initialized by `Jobs.migrate` and Mesh Jobs producer grants for the service roles that call it. The worker name is `structure.new-shape` in the `structure` queue, with a namespace of `bind-project-<project_id>`.
