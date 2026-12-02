# Derived Eq consumer containment successor — HOLD

**Source-only, disposable manual workflow. Never merge, push or dispatch this
draft.** Queue 9; #39 priority. No compiler build, dependency install, service,
production change, dispatch, PR or forge write was done. The source changes
are not evidence of any compiler result or of the scaled Linux limits.

## Preserved identities

| Artifact | Exact commit |
|---|---|
| Authentic Bind source (actual pin ebd49fe) | `8547edcf6454c323333dd6625b074ee864e523cc` (tree `2deadea82fd840d2a4c6b12457d0b964fe47a74f`) |
| Trusted Bind baseline | `8194b459e1d006babcfe783425bb66a00edb1fca` |
| Failed Bind diagnostic | `91bbe40306e1eb7ae88a505224ebc5255da18f68` |
| Actual Mesh base | `ebd49fece6a0d000604eb2c4c7e4b1b20c587469` |
| Return-only | `6a530dbb9161ad08a8b14068e32e781cfa8b8989` |
| Standalone Eq source (source-design PASS) | `2a8709f57c5da550d9506e4ca3b799c0a8dd198d` |
| Hypothetical composition (source-design PASS) | `4d54847736de14ae8a73ccb60063fa667e7d88ec` |
| Prior bounded Mesh draft | `16369962101e67322895154f2037f013b655d0b2` |
| Prior test-harness-only seam | `0c10741332d6c5f2ca3043f7359f3d3bb7c42e92` (tree `40f51ad3d04eb6986e864a3e49ae0dbc69712fd6`) |
| Prior exact shared-interface Mesh successor | `308d4cf49b9bd4588a22db8370223ae6602801a3` (tree `f858a3aa97044eb1695876c5021eac65e5a08cb3`) |
| New common outer-v3 test-only Mesh successor | `7f01784b67fc1ea219af716d6d199bbb67f1b11d` (tree `7599e4acf1f9abf73154c08bd7a4500694700624`) |
| Prior held exact shared-interface Bind consumer | `7a9005c90548b97acb810495883f5ec51abd01c0` |
| Prior held Bind consumer | `330ffe0d98ca5d5a258c1c2da9854961ad56225f` |

The new Mesh commit is a direct child of the prior shared-interface consumer. It modifies
only `compiler/meshc/tests/e2e_context_derived_eq.rs`,
`scripts/tests/m17-derived-eq-bind.py` and a byte-exact test-only snapshot
of common `compiler/meshc/tests/support/m17_outer_adapter.rs`; the production composition, Cargo.lock,
pin and law files are byte unchanged. This Bind diagnostic is a direct
child of 7a9005c9, descended via 330ffe0d from the authentic 8547edc; only this audit
directory and temporary workflow differ.
The original author worktrees and refs were read only.

Retained source/handoff: coordinator CHECKPOINT.md entries for 91bbe403 and
1636996 (NO-GO resource/coverage, source/composition PASS). Common
containment contract SHA-256
`1ec3961e27b6d0f2d10741cfba09e8cabaf0e303abdf6f64df3a88bd88152657`.
Independently audited actual Linux synthetic run 46941306428, candidate
`a91cb81b64c73e5299aeca39aaae93ef02bc83ec`, receipt at
`t3-667af65e/.build/plan-coordination/containment-preflight-v1-actual-audit/`.
The four preflight Python source files are **exact byte copies** from that
candidate. Reuse its Budget, collect, encode, bounded_read, atom, inventory,
mountinfo/statvfs, administrative mount and cgroup ownership primitives.
The real consumer adapter proposes larger, separately checked caps; the
synthetic run does not qualify them.

## Exact coverage and ledger

`packages.json` was derived directly from the two pinned Bind trees:
26/28 package manifests, 13/14 active packages and 68/72 individual law
declarations, no named theorem batches. All active requirements must be
verified and replayed by their own source-built compiler. Three fresh
sequential targets, each local clone, clean commit/tree/lock, source
version, retained binary hash and recheck:
- actual ebd base on trusted Bind: 68/68;
- return-only on authentic Bind: preserve exact 68, verify and replay 72;
- hypothetical composition on authentic Bind: preserve exact 72, verify
  and replay 72, inventories identical to return-only.

The authentic isolated package contains all checked-in miner/redact sources
and the unmodified selected law; its disposable manifest only selects the
pending law root. No original source/law placement changes. Base and
return inventory both require exact E0006 diagnostic including file and
byte span [228,259), line 9 col 10–41, literal source text. Composed
inventory binds first_route; both ordinary and verdict, native and
reference, require the precise V0002 unselected/unbound generated
`Eq__eq__TokenKind` reason, identical inventory identity, no proof output.
All three prior exact V0003 controls (prefer, fit, timestamps) have the
same 2x2 matrix; scalar whitespace inventory identity and active proof
coverage remain. Sixteen exact refusal command labels and results.

Fixed schema generated before launch, not discovered from raw outputs:
397 qualifying commands (including two consumer limit probes), 212 proof
files, 1,463 raw members including a projected shared-relay inventory,
1,465 sealed members with status and manifest. Per-package verify/replay
counts are fixed by exact individual law count; a grouping or count
difference is refusal, not evidence omission. Direct command receipts
must bind outcome/cleanup, raw hash and bytes, sequence, lane accounting,
individual and aggregate proof reservations, build/proof class and hard
file limit; expected active summary counts are verified independently at
seal. Git object reads have a separate bounded source lane and chained
read/cleanup identity, not treated as qualification stream receipts.
Authenticated source tree is reconstructed from exact blobs. All commands
must complete, including expected rc1 checks, before seal. No missing,
unexpected, symlink, oversized, duplicate-sequence or incomplete row
qualifies. Sealing copies only exact raw members using bounded reads into
private staging, verifies all hashes, includes status and manifest within
the cap, then renames atomically. Only success selects the published
directory. Independent 4 KiB HOLD marker is reserved before checkout;
only that precise file is uploadable on failure/interruption.

## Proposed consumer resource envelope — not actual evidence

| Boundary | Proposed hard/source bound |
|---|---:|
| Retained direct stdout/stderr per stream/command | 2 MiB / 3 MiB |
| Workflow and qualification stream lanes | 4 MiB / 12 MiB (600 KiB reserved as before; exact shared call total 30 KiB, ten calls at most 300 KiB retained, no refund of the consumer reserve) |
| Frozen source/target/input tmpfs (proposed) | 513 MiB live / 128 total inodes; root bounded copy <=512 MiB binary, no claimed inherited fsize on privileged copy |
| Nested receipt tmpfs (proposed) | 2 MiB live / 128 total inodes; 30 KiB inherited hard fsize, logical live <= 128 × 30 KiB = 3,932,160 B |
| External journal tmpfs (proposed) | 256 KiB live / 64 total inodes; root-owned /run ancestry, root anchor <=64 KiB, child marker <=256 B source schema and inherited 30 KiB file cap |
| Outer raw/stage working mount (required, not yet wired) | 80 MiB live / 4,096 total inodes; exact flat inventory and root-only logical writes, separate export |
| Isolated build/input/dependency tmpfs | 12 GiB live / 262,144 total inodes, 2 GiB inherited hard file cap |
| Proof/test/ref temp tmpfs | 8 MiB live / 256 inodes, noexec, 30 KiB inherited hard file cap |
| Logical live proof/temp files | <= 256 × 30 KiB = 7,864,320 bytes (separate from live allocation; includes open unnamed files; all producers dropped to runner uid/gid) |
| Proof file production reservation | 268 slots × 30 KiB = 8,232,960 bytes, bounded by 8 MiB; no refund |
| Proof retention | separate 8 MiB actual byte reservation before copying |
| Git source-read lane | 64 MiB, <=3,000 commands; Bind materialization 8 MiB per tree |
| Metadata / status / manifest / reserved failure | 8 KiB / 128 KiB / 512 KiB / 4 KiB |
| Sealed upload | 32 MiB including actual status, manifest and separate failure reserve |

Both proposed mounts use an exact exclusive mountpoint, verify Linux
tmpfs identity, device, ownership, permissions, allocation, inode count,
page size, exec/noexec. All fixed producer processes are enrolled before
exec into a fresh root-owned cgroup, hard/soft file and zero core limits,
empty supplementary groups; exact temp root under the corresponding
mount, no fallback. Source requires cgroup v2 and cgroup.kill, direct
selection and owned empty removal after every command, unmount before
seal. Two proposed real-consumer limit probes read back inherited limits
and filesystem device in the dropped child (not yet executed on Linux).
Build storage is not proof scratch: private Rustup/Cargo home, LLVM archive
and extraction, source clones, fresh targets and retained compilers
are on the build mount. Cargo tests are compiled with --no-run and
bounded Cargo JSON chooses the exact expected 7 test-binary invocations (6 distinct executables);
each test execution is a separate owned process under proof/temp fsize,
not the larger build limit. No claim that a pipe cap bounds arbitrary
Cargo memory or host-wide arbitrary code. The known Mesh build.rs git
version query returns a fixed SHA from the authenticated checkout.

All actual reference verifier temp stdin/stdout/stderr files are created
via tempfile in the inherited proof temp root. All three exact revisions
have verify_process.rs bounded read via take(limit+1); the inherited
hard cap applies at actual writes, independently of reader cap. No
production verifier source modified.

Proof reservation is a **source-bounded producer calculation**, not a
posthoc directory measurement. Exact source has individual laws; native
verify per law emits at most one fresh artifact (verify.rs prove/
prove_admitted_contextual and verify_native.rs save_artifact); reference
proof export at most one .lean and one .ndjson per selected law
(verify_proof.rs save_proof). Each write is to a fresh temp file followed
by persist_noclobber; no repeated overwriting of one bounded file. 212
active native laws × one slot, 16 authentic refusal invocations × two
slots, 8 unit refusal attempts × two slots, 4 nested E2E refusal attempts
× two slots. Reserve the complete maximum before each actual producer;
unused slots and deletion cannot refund. Replay/list/no-run build have
no emit argument. This bounds cumulative file production for those exact
known producers, not all temp generation or arbitrary programs.
Actual individual artifact/checker viability at 30 KiB and 12 GiB build
mount availability are **unproven** and may refuse; no limit increase,
retry or relaxed acceptance without separate authorization/evidence.

## Mandatory common actual outer-v3 relay — held source adaptation

Coordinator's actual independent scoped PASS for Linux run 46963707176,
fixed exact v3 source `3b38179bf99d1d7d1cf96718e6ddf8e2c46d882a`
(tree `4f76f9400745b32317b14ad939d222763354efc8`), covers 17 synthetic
cases, 151 attempts, 138 inner IDs / 276 streams, 145 starts / 136 dones,
16 outer negatives, 998+2 sealed members, exact trip/ACK, fixed small
capacity/concurrent reservations and owned cleanup. The coordinator notes
residual chronology/kernel assertions partly source/runner; v1 16 MiB
exhaustion was separate. No transfer of actual consumer scale or proof
qualification. The prior inner synthetic 46951212277 source remains
recorded separately. Common shared fixed 64 KiB stream / 128 KiB command /
16 MiB lane unchanged. Contract SHA
`e1d15ce9e5f1626444f6e99df537e237b3bff925e2fe1dc47df1be4e0854e63b`.

Exact common v3 executed source digests from local immutable Git objects:
relay.py `2761b66fcaa35504f2f1c5dd84967b8a576084cf32281819de1bdce72c404b33`,
outer_boundary.py `23730cf0a11ae430ea5b891e69085d42ac71da5caf03e54978acac83f10c4139`,
outer_adapter.rs `d77e9632d3010081c867d955b0af39c0ff20779cb86d88ab4d6939ac3320e883`,
unchanged containment.py
`cab49c5d4cf334b06243642685a5fe25dd9b7679894c537dc4a62528bac50259`.

The previous held Bind7a9005c9/Mesh308d4cf4 source used an outdated
Session.validate and handwritten Rust run/ack. This successor:
- Uses the **exact common v3 Rust outer adapter**, byte-for-byte test-only
  snapshot so ordinary test compilation requires no external checkout.
  No duplicate capture implementation or independently maintained
  wrapper. Source byte parity is checked from central Git and Mesh;
  future actual frozen central checkout and source-built test provenance
  explicitly bind the same digest.
- At the diagnostic call boundary, independently assigned authority and
  exact invocation ID are resolved before any fallible relay Startup
  configuration. Call the common guarded_output; inside its closure
  authenticate compile-time CARGO_BIN_EXE_meshc against actual Cargo
  emitted companion, populate exact startup args and explicit per-project
  cwd; central handles exclusive start, trip, ACK and done, both run and
  ACK use that cwd. There is no handwritten run/ack or diagnostic direct
  fallback. Missing setup/authority or assertion failure also makes the
  enclosing test fail and leaves missing external evidence; no positive
  seal. Normal branch and precise existing test assertions unchanged.
- Materialize six complete immutable input projects with the same ten
  exact IDs, file/directory digests and proof refusal paths. Freeze
  source/target/project on root-only executable read-only mount. Bind
  actual compiler and test binary path/hash before/after, exact Cargo
  emitted executable identities and source-build/toolchain receipts.
  Source field uses common normative domain-separated
  SHA256(ASCII("bind.mesh.source.v1") || NUL || ASCII(commit) || NUL ||
  ASCII(tree) || NUL). Preserve separate source_commit, source_tree,
  non-synthetic provenance digest, toolchain digest, compiler bytes and
  test hash. The old custom provenance-record digest is not source
  identity. Known vector and exact source/commit/tree checked against
  central git_source_identity without running a compiler. Canonical
  root-owned Python executable path/hash/version is bound before/after.
- Keep 30 KiB combined per call / 300 KiB raw shared session, 20 s
  per call, 0/1 expected exit and twelve exact target env keys; no
  shared cap change, no refund of original 600 KiB outer reservation.
  All four expected-no-proof nested calls reserve two generation
  slots each: eight pre-reserved outer slots, zero retained shared
  proof files. Preserve 8 MiB proof generation/retention caps.
- Before launch, use central OuterAuthority on dedicated root-owned
  journal mount `/run/bind-m17-derived-eq-journal-<run_id>/authority`,
  external writer uid/gid, independently assigned anchor and exact
  ten-label set. Runner-owned temp ancestry is not accepted. The
  session, target, scratch and journal have distinct actual devices
  and enclosing private namespace/cgroup. Current source requires
  the exact root ownership, protected ancestry and scope checks of
  the common adapter; no stronger arbitrary sandbox claim.
- Once enclosing cgroup is killed/empty/removed, call **only common
  OuterAuthority.validate_session()** as external finalization; it
  validates outer anchor/trip/exact start/done before inner ACK
  ledger. No direct validate_inner bypass. Verify actual frozen
  source, target, compiler/test/interpreter hashes and project digest
  unchanged, zero unexpected proof entries; exact marker inventory
  and actual journal/receipt statvfs and file blocks, then unmount all
  three relay mounts before successful outer cleanup.

The existing 31 projected raw members remain: the ten metadata files
each wrap the exact canonical inner record + its byte hash and actual
ASCII start/done bytes; their twenty direct stream members remain
byte-exact. One identity receipt retains actual anchor bytes, clear
trip bytes, external scope, exact counts and SHA of common finalization,
along with actual journal geometry, source/target/owner/provenance.
The final seal reconstructs the exact expected plan/state, common
finalization and all 22 journal file bytes/hashes independently from
those 31 projected members. Full immutable source/audit pins are
committed by SHA-256 in the identity instead of redundantly embedding
their profile; their exact commit/tree/run remain visible. This fit
the existing 8 KiB metadata cap. No increase in raw names, metadata
or upload budget, no central packed journal v4 dependency. Prelaunch
encoding must still fit the actual immutable path lengths and max
numeric fields; if not, **HOLD**, never truncate or weaken.

### Added exact consumer storage/seal accounting — prerequisite only

The Eq 10-call journal reserves 22 files (anchor + trip + 20 start/done),
24 actual inodes including the two authority dirs, 25 reserved inodes
including a transient entry, 70,912 logical bytes (64 KiB anchor plus
21×256 B), 151,552 allocated bytes at 4 KiB pages (64 KiB + 21 pages).
Proposed independent 256 KiB/64-inode root-owned journal tmpfs;
child file limit remains 30 KiB with much smaller known 256 B marker
schema; root anchor is not an inherited child file assertion. No
v3 actual capacity transfer or packed v4 claim.

The separate nested receipt runtime reservation is 520,192 allocated B
and 39 inodes: ten times rounded combined 30 KiB stream allowance
plus one stream rounding page and 4 KiB record; three rounded 30 KiB
plan/old-new-state slots, hold 4 KiB and two extra pages for temp
overhead; 30 raw files, two dirs, four session files, three transient
entries. This fits proposed 2 MiB/128 inodes. Actual child file caps,
private mount characteristics, permission probes and file blocks must
be independently measured on the exact consumer-size harmless
synthetic Linux profile. Cumulative proof generation is separate.

Outer 397 commands / 1,463 raw / 1,465 final members unchanged:
814 streams + 212 proof receipts + 437 metadata. Conservative complete
logical envelope including status/manifest/failure reserve:
29,097,984 B <= 32 MiB (direct lane 16 MiB minus 600 KiB, nested 300 KiB,
8 MiB proof, 437×8 KiB metadata, 128 KiB status, 512 KiB manifest, 4 KiB
failure). Proposed 80 MiB/4096-inode outer raw+stage work volume reserves
79,115,408 allocated B = two full 32 MiB copies + page rounding for
1,463+1,465 files + four pages, 2,932 inodes including four extra entries.
Root-only export still needs separate bounded verified copy/atomic
host rename; current flat seal provides logical/name bounds, not a
kernel allocated/inode quota. OUTER_STORAGE_SOURCE remains null.

Separately reviewed actual consumer-size synthetic storage preflight
must test harmless files/target, isolated ownership/namespace/cgroup,
read-only target/fixture/input and executable identity, inherited hard
file EFBIG, allocated and inode ENOSPC separately and sparse logical
length behavior, old/new state and exact 10 pairs/trip/ACK and full
receipt/staging/atomic failure export including 1,463/1,465 inventory.
513 MiB/128 target, 2 MiB/128 nested receipt, 256 KiB/64 journal,
8 MiB/256 proof under 30 KiB child fsize, 12 GiB/262144 build and
2 GiB build file, proposed 80 MiB/4096 work profile are not actual
qualified by prior synthetic runs; no actual compiler/build/runner
viability inferred. All source activation fields remain null:
relay-authority.json qualified_successor and consumer_storage_audit,
and OUTER_STORAGE_SOURCE. Source refuses before any producer/mount.
Fresh exact independent source review and actual larger profile
qualification remain required, not source qualification transfer.

## Cheap offline controls

Run (from the new Bind worktree, with the exact new Mesh worktree):
```sh
export M17_MESH_SOURCE=/Users/andreyyurlov/.t3/worktrees/mesh-lang/bind-m17-derived-eq-contained-19adfd7d
python3 -B .audit/m17-contained/relay_adapter_controls.py -v
python3 -B .audit/m17-contained/consumer_controls.py -v
python3 -B "$M17_MESH_SOURCE/scripts/tests/m17-derived-eq-bind.test.py" QualificationContract -v
python3 -B "$M17_MESH_SOURCE/scripts/tests/m17-derived-eq-bind.py" "$PWD"
```
Retained output in offline-controls.txt. Two source-only adapter controls import exact audited v3 source from
immutable Git objects, exercise common schema/project_digest/source
digest and OuterAuthority.validate_session on deliberately synthetic
ledger/marker fixtures (no Session.run/ack, no Rust or target execution).
Negative missing marker/trip/faulted or incomplete ACK/record tampering
refuse. The local fixture projected identity and conservative numeric-field
sample fit 8 KiB; per-ID metadata fits the same cap. Exact numeric
receipt is in offline-controls.txt. These are synthetic source/control
fixtures only, not actual consumer/outer Linux evidence.
Synthetic exact-inventory
fixture only: actual unbound relay refuses; explicit offline-only
fixture adapter exercises full receipt and manifest binding, missing,
extra, symlink, invalid cleanup, altered stream, oversized metadata,
reserved byte cap, actual fork interruption after partial copy and
after complete staging before rename. Exact 68/72 source counts and
10 nested fixture digest/argv inventory checked. Actual local HOLD
invocation exits 1 with zero commands, no mount, no sealed bundle.
No Linux privileged controls, Rust compilation, builds, installs,
compiler runs, proof/replay or relay runs were performed.

Handoff: isolated Bind branch
`t3/m17-derived-eq-contained-diagnostic-19adfd7d` at caller worktree
`/Users/andreyyurlov/.t3/worktrees/bind/t3-19adfd7d`; Mesh branch
`t3/m17-derived-eq-contained-19adfd7d` at worktree above.
Fresh independent Sol protected-path review of source can proceed;
not dispatch authorization. Queue stays 9, #39 priority.
