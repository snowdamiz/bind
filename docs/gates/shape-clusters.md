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

Run from the repository root with **PostgreSQL 18.7** binaries and the
exact source-built compiler for the recorded gitlink. The full runner rejects
any other PostgreSQL version before compiling or starting a database. The
SQL-only diagnostic may still be run against other versions, but cannot
qualify T2.3.2. The script starts a disposable PostgreSQL instance and
initializes Jobs as `bind_migrator`. It applies the pin's
`scripts/fixtures/jobs-role-grants.sql` with producer grants for
`bind_loader` and `bind_worker`.

```sh
# Focused migration-only check; does not run Mesh or Jobs.
python3 lib/registry/cluster/tests/verify.py --sql-only

# Full cluster-specific gate, including meshc test for the cluster package.
export PG_BINDIR=/usr/lib/postgresql/18/bin # Set to the exact 18.7 binary directory.
MESHC_BIN="$PWD/.build/toolchain/bin/meshc" python3 lib/registry/cluster/tests/verify.py
"$PWD/.build/toolchain/bin/meshc" verify lib/registry/cluster --json
```

Set `BIND_MESH_SOURCE` if the recorded Mesh source is outside
`vendor/mesh`. Classify the pending-law files with the exact compiler using
the repository pending-law gate before claiming D20 qualification.

## December 2 — exact local stack recovery (UNQUALIFIED)

- Original #54 source: `814cb0a459512459ff6b35c51f12797edc3802ac`;
  old #52 base: `26e0cfaa4a6de0c57f01652cbdeb463bc6cf3bea`. The original
  task delta is retained verbatim in `4def6ab6375417874cfee6b450c741578a262609`
  (17 paths). This receipt and the stricter full-run PostgreSQL version
  preflight are subsequent task-local changes.
- Combined parent: `d6c4fbcf6219c07743c47b1d2f5abb613f15560b`,
  merging actual landed main `dddb5cfd97e50f1bdffb2db67dd798db741ace7b`
  and latest local #52 Drain
  `4ee47f9f17cef5a497c37d6d24f86e6aade5bcdc`. Main supplies the canonical
  #53 registry, #49 schema and Mesh gitlink
  `26acb0a048f590ed79d419cdee3caa04f71e621c`. No parent implementation or
  pin is changed by #54. All four task migration files match the original
  #54 blobs and the historical SHA-256 digests above.
- #52 remains a prerequisite, **not a qualified parent**. The historical
  284e8485 receipt reports GA .88450 / FGA .209524 (default) and GA
  .90850 / FGA .227488 (order 3109); both fail FGA ≥ .60. The active
  whitespace law returned V0003; pending Drain `patterns.law` and
  `timestamps.law` returned E0069 unknown `Fit` and `Input`,
  respectively. Preserve the [Drain report](miner-drain.md). These
  results do not constitute qualification at the newer Mesh pin.

Source inspection only: the recovered implementation still scopes candidate
lookup, observation receipts, cap charges and cluster identities to the
project (and service where applicable). Under the project transaction fence,
it restores candidates in order, maintains the identity while refining the
pattern, increments the count and uses `greatest` for last-seen time.
The shared scrubber and UTF-8 sample prefix are used on both write branches.
The marker and native `Jobs.enqueue_in` remain in the same borrowed
transaction; the uniqueness and request key bind the exact three cluster
identity arguments. No custom queue or per-record job admission is introduced.
These are source properties; concurrent behavior, the new Drain matching
against historical patterns, and native Jobs transaction/receipt semantics
still require the actual fixture.

Offline checks: exact union parent and task blob comparison, migration hashes,
Python AST and package TOML parsing, workflow YAML parsing, whitespace diff
check, ownership (simulated exact `shared` label) and static law inventory.
The inventory retains two active targets (`has_shape`, `admission_allowed`)
and four pending targets (`valid_rec_seq`, `shape_job_spec`, `encode_kind`,
`decode_kind`). No compiled law binding, proof or pending-law verdict is
claimed for this checkout. V0101 is a binding failure, **not V0003**;
inventory/binding failures must be retained and resolved rather than
classified as unsupported or removed from the requirement set.

The host has less than 12 GiB available (5.9 GiB at the final initial
source check). The retained exact-pin artifact is Linux x86-64 ELF, not
a runnable macOS arm64 compiler. No container, compiler build, dependency
installation, database launch, live service or credentials were used.
The actual PostgreSQL 18.7 + pinned Mesh compiled tests, concurrent
one-job-per-cluster gate (including retries, commit rollback, caps, tenant
isolation, migration/route replay and prune), active law verification and
strict pending-law classification remain **NOT RUN**. Resume only after
the disk threshold and coordinator authorization. #52 grouping/law
qualification is independently blocking; fresh independent Sol review,
protected-path review and required hosted checks remain after qualification.

## December 2 — hosted diagnostic and test-binding correction (UNQUALIFIED)

The isolated registered-workflow diagnostic
[run 46898125688, toolchain job 143519984984](https://github.com/snowdamiz/bind/actions/runs/46898125688/job/143519984984)
used temporary branch head `fd8cbef5bcd4f78f0596e5cf4a486fcc2f91a290`,
directly above task source `21264abb920ece11d99e7e07ced09540fae9da9a`.
The raw toolchain log is retained locally at
`/tmp/bind-dec2-failure-triage/pr54-toolchain.log` (SHA-256
`df52ffea49a722b04e23e3740f5ba35075812fe12f82f2edbceaaaad3323c95a`).

The source toolchain reported `meshc 0.1.13 (git ebd49fece6a0d000604eb2c4c7e4b1b20c587469)`;
all six packaged component/metadata checksum checks passed. The required
Bind Mesh regression job then exited 1 compiling
`lib/registry/cluster/tests/decisions.test.mpl`, with exactly two E0036
diagnostics: the first at line 51 (`Json.parse(shape_job_spec(...))?`)
and the second at line 90 (the nested `Json.parse(encoded)?`).
The unit-returning test bodies cannot propagate `Result<Json, String>`.
The guarded cluster job correctly failed its toolchain prerequisite;
**no PostgreSQL 18.7 / Jobs fixture verdict was produced**. The active
and pending law gates were not run by this diagnostic.

The task-local source correction replaces all 50 Result propagation
sites in the two unit-returning tests with an explicit `checked`
case helper, returning the Ok value and panicking on Err (the same
helper pattern compiled earlier in the exact-pin service-path tests).
Existing explicit Option cases are unchanged. The original test
expressions, assertions, expected values and negative controls are
retained. No production source, fixture, migration, law, workflow or
Mesh pin changes accompany the correction. Compilation, active and
pending law classification, and the real disposable cluster fixture
are still pending; this is a source-only correction for independent
review and one branch-only diagnostic rerun, not task qualification.
The original diagnostic workflow must never be merged into #54 or main.

## December 2 — second hosted diagnostic: matching-contract conflict (FAIL)

[Run 46916684303, PostgreSQL/Jobs job 143596537498](https://github.com/snowdamiz/bind/actions/runs/46916684303/job/143596537498)
ran diagnostic `3621289bdc362b1f5e90669130a7ab39f0e28d3e` directly
above independently reviewed source `3e9a3a13bfdcac4176adbfecc2ce2a234bba9c02`.
The compiler job, download, extraction and compiler receipt succeeded
at Mesh `ebd49fece6a0d000604eb2c4c7e4b1b20c587469`; the fixture printed
PostgreSQL 18.7 (Ubuntu 18.7-1.pgdg24.04+5) and 6/6 compiled cluster
decisions tests passed. The actual compiled driver ran migrations and
Jobs initialization, and the legacy route/index/receipt checks passed.
The fixture then exited 1 at `verify.py:234`:

```python
assert record(108, "req_92abc worker sustained") == "drain-v1:103"
```

All preceding assertions in `spans_across_upgrade_and_restart` had
returned, including the database restart, immutable receipt replay,
variable-width reason/host span, changed-key negative, count, and one
job for signature 101. The traceback does not print the actual returned
signature; do not describe a source prediction as an observed result.
The remaining fixture sections did not run; no active or pending law
qualification was reported. The raw log
`/tmp/bind-dec2-failure-triage/pr54-cluster-r2.log` has SHA-256
`9e0a8143af2c341ddd1551425ec08fc9467d98b1d8964b114b98143429ee917f`.
[Hosted failure receipt](https://github.com/snowdamiz/bind/actions/runs/46916684303/artifacts/15626288117).

### Source diagnosis

The original #54 fixture (`814cb0a459512459ff6b35c51f12797edc3802ac`)
seeded signature 103 before the route migration with all three tokens
literal: `req_18452 worker ready`, branch `*`. The matcher at that
revision admitted two exact matches out of three on a common head;
the test deliberately changed the last word so the tail was different.

The composed parent now includes #52's
`867789638e449abc17943a1bb03bd651be946c1c` (Require independent evidence
before generalizing an isolated terminal word). This is a deliberate
matching rule, not an accidental regression in registry persistence.
The [parent receipt](miner-drain.md#production-behavior-implemented)
documents the requirement and the negative witness
`391 queue drained` vs. `655 queue halted`. Its active
[`terminal_slot_evidence` law](../../lib/miner/laws/anchored-slot.law)
requires a preceding delimiter or at least two literal anchors and a
recognized value elsewhere; a class-masked identifier and one word
are insufficient. The plan ([§6 Miner](../plan/06-ingest-storage.md#miner),
[§21 E2.3](../plan/21-task-breakdown.md)) requires class masking,
clustering and one job per cluster, not an unconditional match merely
because a head route agrees.

Source trace at the exact failed parent:

1. `registry_drain_identifier` in the route migration recognizes the
   historical literal as `req_`. The generated head key is
   `md5('identifier:req_')`, already asserted before the failure.
   `RegistryCluster.decode_token` calls `classify_identifier`;
   the original and fresh input match the same identifier grammar.
   The new input's short identifier does not meet the long-digit or
   entropy scrub thresholds. Both token lists are therefore
   `[Identifier(req_), Literal(worker), Literal(ready/sustained)]`,
   with identical spacing but incompatible final literals.
2. `write_observation` selects within project 6/service compat on
   head OR tail; signature 103 is eligible by head, not by the
   distinct tail keys. `restore_patterns` restores the decoded tokens;
   `Miner.routes_for` recomputes the routes, not the old `*` branch.
   `best_match` calls `fit` with `same_first=true`. Candidate eligibility
   is not a promise of acceptance.
3. In `miner_match.mpl:80-116`, slots 0 and 1 match. At slot 2:
   `width=3, matches=2, wildcards=0, literal_anchors=1,
   established_value=true, delimiter_before=false`. Thus
   `terminal_slot_evidence(1,true,false)=false` and `slots` returns
   None before the similarity threshold. No existing span is present;
   `fits_span` takes the two-token common prefix and no tail, trims
   the prefix to zero because no retained colon/equals exists, and
   cannot meet the anchor floor. `fits_anchored_slot` rejects
   `limit=2 < 3`. There is no fallback fit.
4. With no match, `observe_restored` creates a fresh cluster with ID
   one beyond the restored rows. `write_observation` assigns
   `drain-v1:108` (source-predicted, not observed in the log).
   This is the expected split under the parent rule. An existing
   observation receipt is returned before tokenization and is not
   reclassified or changed.

The original positive assertion is retained in the reviewed source
and both diagnostic refs. Reconciling the two task fixtures requires
a separately reviewed test-only change, not bypassing the matcher in
the registry or weakening the evidence law. #52's GA/FGA and law
failures remain independently blocking. No compiled rerun was
performed on this host.

### Separate fixture reconciliation proposal — REVIEW REQUIRED (NOT RUN)

This test-only follow-up preserves the intended head-only upgrade
check and signature instead of unconditionally accepting the newly
created cluster. It is separate from the evidence-only failure record
`a21e36842a713809d4ae01998f3864ee6533e773`, on which the exact
original failing fixture remains intact.

- Positive: pre-migration signature 103 still stores a literal
  `req_18452` on branch `*`, but now has two independent literal
  anchors (`worker node`). The two subsequent observations with
  identifiers `req_92abc` and `req_87192` and terminal values
  `sustained` and `delayed` must both return **drain-v1:103**.
  The original head/changed-tail condition is asserted directly
  against the generated keys before recording. After each fresh
  driver invocation and receipt replay, the positive must have
  exactly three observations, the retained typed head `req_`,
  one terminal Wildcard (not a Span), and no tail key.
- Hard negative: the original three-token legacy pattern
  `req_18452 worker ready` is still seeded verbatim before migration,
  as signature 120 under a separate synthetic service. The original
  fresh inputs `req_92abc worker sustained` and
  `req_87192 worker sustained` must share a *different* signature 121.
  A new ready observation must match 120, and replay of a sustained
  receipt with ready text must still return 121. Assert the exact
  counts, literal terminal words and four immutable receipt mappings.
- Two independent Mesh regression cases call the actual registry
  decoder, guard scrubber, tokenizer, restored-candidate miner, and
  renderer. They use the same literal legacy tokens and inputs as the
  PostgreSQL fixture, assert both identifier routes and distinct
  rendered tails, test the one-anchor rejection and the two-anchor
  refinement, and re-decode and restore the refined pattern before
  the third positive observation. They do not call a substitute miner.

Local static checks (no native run): evaluated the exact extracted
parent scalar expression with 1 and 2 anchors (false and true,
respectively); checked the matcher blob equals the deliberate #52
commit's blob; compared the parsed Python seed rows with the Mesh
test JSON, including the distinct tails and identifier grammar;
parsed the Python fixture AST and confirmed only schema expectations,
legacy seeding and the targeted upgrade/restart method changed. The
production Mesh/SQL code, parent law and metrics receipt, and all four
migration blobs are byte-identical to reviewed source `3e9a3a1`.
No compiler, database, container, installation, deployment, or
remote mutation was performed for this proposal. The exact pinned
compiled cases, full disposable PG18.7/Jobs gate, law classification,
and fresh independent review remain required. The #52 FGA HOLD is
unchanged.

## Package contract

`RegistryCluster.record_unknown` takes the loader's original `rec_seq` and the text that reached Drain for an authorized project and service. The registry scrubs the text before storing a sample or a pattern. Its transaction serializes cluster selection and cap admission within the project. The cluster signature stays fixed as the Drain pattern changes.

`RegistryCluster.enqueue_due` is the entry point for a periodic sweep of an authorized project. The sweep lets quiet clusters qualify without another observation. The loader integration owns the sweep schedule. Job arguments contain the project ID, service name, and signature. The worker can use those fields to read the samples under project RLS.

The package requires a database initialized by `Jobs.migrate` and Mesh Jobs producer grants for the service roles that call it. The worker name is `structure.new-shape` in the `structure` queue, with a namespace of `bind-project-<project_id>`. No model or external integration is invoked by this package or its gate.

## December 2 — actual R3 PG18.7/Jobs and focused law receipts (scoped PASS / laws FAIL)

The independently authenticated [PG18.7/Jobs run 46924003915](https://github.com/snowdamiz/bind/actions/runs/46924003915)
passed both jobs on `a52bde8bcdd57ef77f8257951053c4434767d2e9`, sole
parent `f1d49f74dbef1ddcb5a78fb8651e7f6896be835d`, recorded Mesh pin
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469`. The actual producer
passed 214 regressions; the cluster gate passed 8/8 tests and ten
integration milestones plus the final completion line. See the retained
[receipt artifact 15629969134](https://github.com/snowdamiz/bind/actions/runs/46924003915/artifacts/15629969134),
SHA-256 `a14a1e3b1628281be71e2a8af580bfe54b746fc83586e79ee495e1b119fa4447`,
and coordinator `.build/plan-coordination/pr54-r3-audit/AUDIT.md`.
The record is scoped to the exact source/pin; no laws ran in that gate.

The separate [focused law run 46930711299](https://github.com/snowdamiz/bind/actions/runs/46930711299)
used the same source parent/pin and temporary diagnostic head
`f03d4c17be0a26cc7362687a3d363fb417c8a79d`, tree
`2d1a9b8f89faf11b04dfbec04e30257e307031fb`. Its successful exact-pin
producer passed 214 tests (including 8/8 cluster tests); the authenticated
diagnostic completed all 20 inventory/verdict commands across four
isolated roots. The collector exited 1, retaining every raw result. No
PG/Jobs or FGA rerun was done in this law diagnostic.

| Requirement | Actual inventory / verdict on R3 |
| --- | --- |
| `has_shape/1` (active) | P0201, file-level parse failure |
| `admission_allowed/4` (active) | Same P0201, no bound law |
| `encode_kind/1` (pending) | E0069 unknown type `TokenKind` |
| `decode_kind/1` (pending) | Masked by the preceding codec error |
| `shape_job_spec/3` (pending) | Bound in both inventories; genuine target-specific V0003 in native, reference and independent native |
| `valid_rec_seq/1` (pending) | Bound in both inventories; genuine target-specific V0003 in native, reference and independent native |

The first four targets have no observed bound requirement digest;
P0201/E0069 are not V0003. The two successful inventories and all
corresponding verdict reports agree on these full digests:

- `shape_job_spec`: `f770230711dcadaac7a5a74be9f62b34105b22048cbed75e58e77dd8126442c2`.
- `valid_rec_seq`: `998cb0a309c84be7dd07e5ec0d16f7aff0b1a04a485b5ee9a04555503734e130`.

The refusal is the actual signature-domain gate, not independent
solver equivalence evidence. None of the six laws was verified or
replayed; zero proof artifacts. The exact
[law receipt artifact 15632914472](https://github.com/snowdamiz/bind/actions/runs/46930711299/artifacts/15632914472)
is 79,921 bytes, SHA-256
`5a966a656a7c79851cf1712289953463b58bc604304837fb052017abb8988761`.
The independent audit is
`.build/plan-coordination/pr54-r3-law-audit/AUDIT.md` (SHA-256
`8225ef2fdfcd8d32ce8f426eefc39e6b0f79d3cb8587a8d17d51a72c6d4f7f37`);
its complete audit manifest was rechecked read-only.

### R4 binding-only source correction — NOT RUN

The pinned law parser requires one target import per statement. Split
the two-target comma import in `laws/admission.law` without changing
either law body, target or active root. For `laws-pending/codec.law`,
select the actual public nominal type with
`context from MinerTokens import TokenKind`. The unchanged cluster
manifest already directly depends on `bind-miner` at `../../miner`;
`miner_tokens.mpl` declares the actual public `TokenKind` enum. Both
private target imports, bodies and pending classification are retained.

This corrects only the observed syntax and type-context binding defects.
It does not establish that the codec's equality, constructors, nominal
proof-model admission or either scalar law will verify. If a further
binding error still masks another target, retain the actual error and
review the next narrow change separately. The two observed V0003
requirements remain unchanged and will be exact digest/status controls
in the separate held R4 diagnostic; no digest is assumed for the other
four targets.

The production Mesh, SQL migration, fixture, tests, manifests, root
classification and pin remain byte-identical to R3. Both prior R3
diagnostic refs and audited receipts survive. No compiler/database run,
build, install, dispatch or external mutation is performed for this
source-only correction. Fresh independent review, actual exact-pin
active/pending verdicts and independent replay, trusted-base preservation,
current-base integration after #47/#52 and required checks remain open.
#52 FGA remains FAIL; full #54/T2.3.2 remains HOLD.
