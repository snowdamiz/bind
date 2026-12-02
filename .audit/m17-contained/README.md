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
| New test-harness-only Mesh successor | `0c10741332d6c5f2ca3043f7359f3d3bb7c42e92` (tree `40f51ad3d04eb6986e864a3e49ae0dbc69712fd6`) |

The new Mesh commit is a direct child of the bounded draft. It modifies
only `compiler/meshc/tests/e2e_context_derived_eq.rs` and
`scripts/tests/m17-derived-eq-bind.py`; the production composition, Cargo.lock,
pin and law files are byte unchanged. This Bind diagnostic is a direct
child of 8547edc; only this audit directory and temporary workflow differ.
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
| Workflow and qualification stream lanes | 4 MiB / 12 MiB (600 KiB of qualification reserved for nested relay, not double-spendable) |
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

## Mandatory shared nested compiler relay — INTEGRATION HOLD

Coordinator's new shared relay contract SHA-256
`e1d15ce9e5f1626444f6e99df537e237b3bff925e2fe1dc47df1be4e0854e63b`.
No independent/broad relay was built here. The test-only opt-in
`verify(root,args,invocation)` passes stable invocation ID, exact embedded
Cargo compiler executable, cwd/project and original argv to the future
shared relay. Normal non-diagnostic tests retain their existing direct
path; once diagnostic temp env is present direct fallback panics. The
ten exact IDs, normalized argv, expected rc, proof slot suballocation,
and exact file SHA-256 maps are in relay-plan.json, independently
reconstructed from the pinned fixture by the offline controls.

At the actual E2E test boundary the supervisor must bind the shared
reviewed executable path, digest and contract; bind the exact
`target/debug/meshc` companion from the candidate source build, compiler
version/toolchain/tree and hash before/after; set required relay env and
exact shared interface. It must validate the relay's actual durable
nested invocation ledger, no missing/extra/duplicate/reused/failed
commands and exact bytes/return semantics; normalize to the 10 × three
raw/metadata receipt files plus identity receipt expected by CAPS.
A nested overflow/timeout/refusal marker is never convertible to
expected E0006/V0002; independent external qualification fails regardless
of test assertions. The 8 nested proof slots are already reserved by
the enclosing E2E launch, not allocated again. The 600 KiB reserved
nested stream lane is separate from direct forwarded bytes. Reference
temp output remains under the exact proof mount/fsize even when nested.
The relay call interface/environment names are a proposed seam, not a
claim of compatibility with an unpublished helper.

**Both SHARED_RELAY_SOURCE and SCALED_LIMITS_ACTUAL_AUDIT are unbound;
the supervisor refuses before opening any mounts or launching a producer.
relay_environment, reconcile_relay and verify_relay_receipts also refuse.
No environment input can bypass the source HOLD.** Future exact successor
must bind the shared relay only after its independently reviewed actual
Linux synthetic result, and obtain independent actual evidence for the
consumer-specific larger kernel limits/nested receipt and storage
boundaries. Then re-review the final exact source plus temporary workflow
and obtain specific coordinator dispatch authorization. No current
producer/dispatch eligible even if source-only controls pass.

## Cheap offline controls

Run (from the new Bind worktree, with the exact new Mesh worktree):
```sh
export M17_MESH_SOURCE=/Users/andreyyurlov/.t3/worktrees/mesh-lang/bind-m17-derived-eq-contained-19adfd7d
python3 -B .audit/m17-contained/consumer_controls.py -v
python3 -B "$M17_MESH_SOURCE/scripts/tests/m17-derived-eq-bind.test.py" QualificationContract -v
python3 -B "$M17_MESH_SOURCE/scripts/tests/m17-derived-eq-bind.py" "$PWD"
```
Retained output in offline-controls.txt. Synthetic exact-inventory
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
