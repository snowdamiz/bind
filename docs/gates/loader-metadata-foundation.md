# T1.4.1 local atomic metadata foundation

**PASS for the local PostgreSQL foundation only (Guardbbde9114, 2026-12-04).**
The corrected fixture passed its single local invocation. T1.4.1 remains
open. No service activation, publication, or independent review took place.

## Source and premise

- Bind parent: `595688d2baf93ebe3a60d3aa065426f92c595d31`, tree
  `89bbd5bf0f17e2c266191cd0f6d80b7a51dd5110`.
- Recorded Mesh gitlink: `946f6a0c02c6966c40be03ca0f84cb4d2443444b`.
  All 96 active law declarations, pending law files, and the Mesh gitlink
  match the parent byte for byte. No fresh compiler or law execution took place.
- Preserved original staged tree: `c97c9de3f6b2c868dc646a287983f2c9315f2257`.
  The coordinator's patch had SHA-256
  `b1eb9058360df17a1357b3cb3bc074826ba7ec28016e32e0c67688477e8de676`.
  Applying the patch to the exact parent recreated that tree before any edit.
  Both new migration files retain their original bytes.
- Historical inputs: `3032e6e` and `a5e98a3` have identical loader metadata
  migration and Python fixture bytes. The new pair is
  `20261204213828_loader_metadata.{up,down}.sql`, after all 11 existing
  pairs as required by the real migration runner.
- Current model: [§6](../plan/06-ingest-storage.md#metadata-durability-across-postgres-failover),
  [T1.4.1](../plan/21-task-breakdown.md#e14-loader-section-6), and the
  committed `evals/loader-protocol` implementation. Registration floors
  use the clock and current bound, claim identities are global, and open
  streams hold down the exclusive bound. The model separately fences
  authoritative operations after metadata uncertainty; a consistent
  image alone cannot establish completeness.
- Prior evidence recorded by Guard7f25b5d0: [R7 local focused receipt](../../evals/loader-protocol/evidence/r7-restack-focused.txt):
  verified all embedded executable SHA-256 hashes against this checkout.
  It reports 83 named schedules / 3,487 checkpoints, 86 controls, two
  6,000-seed intervals at the earlier recorded pin.
- Prior evidence recorded by Guard7f25b5d0: [Hosted run 47216182519](https://github.com/snowdamiz/bind/actions/runs/47216182519)
  succeeded on `2cef39c5733b4ad1624f6e7c237283f3a2f5b595` (same Mesh
  gitlink). All four campaign jobs, named/control job and aggregate
  succeeded. The downloaded aggregate reports 1,000,000 schedules,
  60,293,337 checkpoints, 83 named schedules, 86 controls. Its executable
  hashes and committed evaluation and workflow source match the parent.
  Neither this nor the prior receipt proves live store durability.

The candidate ports the historical local transaction operations only.
It removes the historical gateway and loader grants and changes the
functions to invoker rights. The internal watermark refresh does not
expose publication authority; the terminal evidence value is an opaque
reference, not a verifier. No service-package or existing migration changes.

## First failure and correction

Guard7f25b5d0 applied all 11 prior canonical migrations, then the new
migration. The fixture stopped at SQLSTATE 42883 because its
`regprocedure` lookup omitted the flush-time `bigint` from
`loader_mark_segment_loaded(integer,bigint,bigint,bigint,boolean)`.
No ordinary loader transactions or migration reversal ran in that attempt.

Guardbbde9114 changed only that fixture signature and this report relative
to the preserved tree. Before the new invocation, a static comparison
checked all eight lookup signatures against the up and down SQL, all 37
ordinary named call sites against the canonical function argument types,
and all application columns against the canonical migration and runner
definitions. No other fixture typo was demonstrated. Neither runtime SQL
nor role or ACL policy changed.

The first failure and its original source manifest remain at
`~/.local/state/t3-pstack/review-receipts/guard7f25b5d0-loader-metadata.ZIqrEs/`.
A verified copy of the original receipt is in the successor receipt's
`original/` directory.

## Actual fixture result

Command: `LC_ALL=C PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin TMPDIR=<owned-scratch> python3 -B db/tests/migrations/loader_metadata/verify.py --diagnostics-dir <owned-receipt>`.

The disposable PostgreSQL 17.11 Homebrew aarch64 instance used the
canonical role bootstrap and migration runner. The fixture observed an
actual Unix-socket connection, disabled TCP listening, and database
collation and character type C/C. No external database, credential,
failover, or object-store operation took place.

| Check | Actual result |
| --- | --- |
| Prior canonical migrations and upgrade | PASS, all 11 prior pairs and new pair |
| Owner and ACL catalog inspection | PASS, no runtime grants observed |
| Registration, floor, concurrent claim and exact identity replay | PASS |
| Loaded prefix, equal flush times and exclusive local watermark | PASS |
| Ordinary retirement, transaction rollback, and retained bound | PASS |
| Serialized registration, ordinal gap on rollback, and lease epoch change | PASS |
| Canonical no-op replay | PASS, schema, history, and local data preserved |
| Candidate down and reapply | PASS, prior schema, history, and seed project restored before reapply |
| All 12 canonical downs and full reapply | PASS, empty schema then full schema, ordinary claim and replay |
| Track ownership | PASS, evaluation track and two exempt timestamped migrations |
| Independent review and hosted qualification of this candidate | NOT RUN |

The fixture used synthetic project 11, organization
`00000000-0000-0000-0000-000000000011`, and shards 11, 12, and 13.
Terminal references such as `fixture-only:b-1` are synthetic local inputs,
not provider evidence.

The fixture exited 0 after one invocation. PostgreSQL shut down, and the
owned temporary database and scratch directory were removed. The receipt
is at `~/.local/state/t3-pstack/review-receipts/guardbbde9114-loader-metadata.bo35u7/`.

### Selected raw SHA-256 evidence

```text
# First failure (unchanged)
c8195a628a15e549a93696fd90571ad9cc09f9523733c1a59a6727f1f5c6a214  original/SHA256SUMS
428cdb550f1ee1722127566b52ff26c587f059eb6566750c41b678d9a307651e  original/source-SHA256SUMS
87719ac623e0d8facadade84e99bd07e57ba8a1039665a6855f43926d9d4406b  original/postgres-fixture.txt
4b27de7fafd3a2eeb6ba74502c72faa2abd7d6992267884b7d972b1c72514e84  original/postgres.log

# Single successor invocation
499e930b0aec661e63540060dbf653a96b809a0a0e9231414655b18ff0239052  fixture-exit.txt
ae60a32d9cc63baeda81c803ddf076a960a0f89bb8ec1ed41b26c0cacd7ccf8d  postgres-fixture.txt
f2689404f517895625c76a84023ba8769601387c3bfb3e2259886bd19b0d9cae  postgres.log
43c8ec899c571f269604cca93773c7918a0c0a14692d6d263aaf3e42b691d989  static-source-audit.txt
```

## Remaining holds

The local gate passed. This does not establish external durability,
complete metadata recovery, or service authority.

T1.4.1 remains open pending qualification of
external registration and append authority, durable promotion and
complete metadata recovery (including empty registered streams and
original ordinals/cursors), R2 conditional-write and listing/sentinel
races, actual lease/service integration, finish and watermark-consumer
durability, and real loader/store replay. No local commit or fixture
can qualify these external obligations.
