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
| New exact shared-interface Mesh successor | `308d4cf49b9bd4588a22db8370223ae6602801a3` (tree `f858a3aa97044eb1695876c5021eac65e5a08cb3`) |
| Prior held Bind consumer | `330ffe0d98ca5d5a258c1c2da9854961ad56225f` |

The new Mesh commit is a direct child of the prior held seam. It modifies
only `compiler/meshc/tests/e2e_context_derived_eq.rs` and
`scripts/tests/m17-derived-eq-bind.py`; the production composition, Cargo.lock,
pin and law files are byte unchanged. This Bind diagnostic is a direct
child of 330ffe0d, whose parent is the authentic 8547edc; only this audit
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

## Mandatory shared nested compiler relay — held exact integration

Coordinator reports independently audited actual Linux synthetic run
46951212277, exact source commit
`cca93e5a6a385cd3803d12ceba2b796f27552bce` tree
`355784ce22bf10a18513fc345af8391b706eafc8`, PASS only fixed shared
64 KiB stream / 128 KiB command / 16 MiB lane. The exact local Git
objects supply relay.py SHA-256
`11185239c327118bc9055fb028edba7a1b408f88092675b018738f4275e6b747`
and the same audited containment.py hash. Common nested-relay contract
SHA-256
`e1d15ce9e5f1626444f6e99df537e237b3bff925e2fe1dc47df1be4e0854e63b`.
Startup pre-ledger sticky failure correction remains assigned centrally.
**The audited base is not the final eligible source pin.** The immutable
relay-authority.json records the observed exact base and fixed scope;
qualified_successor and consumer_storage_audit are null. Future binding
requires exact corrected commit/tree, both code hashes, independently
audited actual startup-sticky run/digest and exact consumer profile; the
old base cannot be substituted. Future exact workflow must authenticate
and fetch the corrected source at fixed .diagnostic/relay-source; this
draft does not fetch it or otherwise enable the producer.

This is a consumer adapter, not a competing relay. relay_adapter.py
binds the actual reviewed shared Python module and calls its Session
create/validate. No capture, forwarding, lock/reservation, ack or
sticky-fault implementation is duplicated here. Before the actual
enclosing E2E cgroup launches, the adapter:
- verifies the two executed shared source hashes against an eventual
  immutable pin and exact Git source commit/tree; copies only those
  sources to the owned root-only target volume;
- requires exactly the actual Cargo JSON companion binary and E2E test
  binary from the clean candidate source compilation, exact embedded
  CARGO_BIN_EXE_meshc path; hashes companion and test executable before
  and after, copies companion byte-for-byte (bounded <=512 MiB), binds
  target path/hash, actual compile receipt, commit/tree/lock, composition
  and exact Rust/Cargo/LLVM receipt identities in source/toolchain
  provenance digests;
- materializes six exact input trees, including every law, source,
  manifest and collision variant; shared project_digest covers the
  complete file/directory inventory (no exclusion); ten call IDs map to
  those six immutable contexts. Original inventory and four refusal
  modes use the same original input path. Freeze both source and target
  and complete project inventory read-only. Output paths for these
  expected-no-proof invocations are separate proof scratch; the normal
  non-diagnostic tests retain their original temp fixture path/assertions;
- opens a separate bounded nested receipt mount and binds the fresh
  enclosing cgroup, private mount namespace, scratch/target/receipt
  devices, exact cwd/project digest, exact allowlisted target
  environment (12 keys, owned temp root) and normalized original argv.
  No relay env or user credentials reach the target.
- builds the exact shared compact plan, with each total **30 KiB**
  combined, 20 s, expected 0/1 exit, raw_cap 300 KiB, proof_cap 0. The
  actual fixed 64/128 KiB interface is not reconfigured. The previous
  outer 600 KiB nested reserve remains unchanged. The four expected
  refusal calls reserve two production files each (8 generation slots
  included in nonrefundable outer proof ledger); shared proof=None
  means no retained proof file, never zero production allowance.
  Prechecks exact plan and worst-case shared metadata encoding against
  inherited 30 KiB fsize and 4 KiB shared metadata cap.

The Rust diagnostic-only branch now invokes exactly
/usr/bin/python3 -I -B <immutable relay> run <session> <plan_sha> <ID>
<frozen target> verify <canonical project> ... --json with env_clear
and exact cwd, then acknowledges observed exit and stdout/stderr lengths
and exact bytes over bounded stdin using the shared ack command. No
direct target fallback with diagnostic temp env, no shell, abnormal
status or 125 refusal/ack failure panics rather than becoming a compiler
diagnostic. The original assertions remain, including exact four modes
and absence of evidence; no actual compiler assertion is claimed run.

After the enclosing owner has been killed/emptied/removed, actual
Session.validate must independently find complete, acknowledged, no
fault, exact receipt inventory. The adapter rehashes source, compiler,
test harness and project trees and requires empty proof output. It copies
30 exact shared metadata/stream members + one identity receipt into the
existing 1,463-member raw inventory. The final seal reconstitutes the
canonical shared plan and state SHA, verifies all per-invocation raw
bytes/hashes/argv/env/cwd/identity/owner/exit, exact Cargo and version
receipts, outer cgroup/namespace/device/hard-file/8-slot boundary and
nested mount geometry. Target and nested receipt mounts independently
unmount before successful outer cleanup. Missing/extra/faulted/unacked
or abnormal invocation cannot yield qualifying publication. A corrected
shared Session schema or initial member-layout change requires fresh
adapter review, not an extra-file or sticky-fault exception.

### Remaining actual consumer-size synthetic prerequisite

No compiler/runner work is authorized here. The earlier 46951212277
proves actual harmless Rust relay at its own profile, and 46941306428
proves the small synthetic containment mechanisms. They do not prove
this profile. A separately reviewed/authorized first-party synthetic
Linux run (no Mesh compiler) must attest:
- 513 MiB/128-inode frozen target volume, bounded root copy of an inert
  max-size target/storage fixture, actual executable/read-only/mount
  identity and source bytes; the root bounded copy limit is not an
  inherited kernel fsize claim;
- actual 2 MiB/128-inode nested receipt and 8 MiB/256-inode proof temp
  profiles, 30 KiB hard child fsize (EFBIG including real nested temp
  and atomic state/receipt files), independent ENOSPC allocation and
  inode exhaustion and sparse logical length accounting. Logical
  file-count × per-file limits are distinct from allocated-page caps;
  deleting files cannot refund the 8 MiB cumulative proof reservation.
  The 12 GiB/262144-inode build mount and 2 GiB hard child file ceiling
  are also separate; do not infer actual Cargo/LLVM viability.
- actual full 1,463 raw + 1,465 sealed member layout, 397 command rows,
  manifest/status/failure reservations inside 32 MiB, simultaneous
  raw/staging allocation and inode use, interrupted private export and
  exact host artifact selection. Proposed 80 MiB/4096-inode owned
  work volume leaves room for both copies plus 4 KiB page rounding;
  root-only export must independently rehash before atomic host rename.
  Current flat root-owned seal has source-enforced logical size and
  exact file inventory, **not a kernel hard allocated/inode quota**
  for outer work. OUTER_STORAGE_SOURCE is explicitly null until
  separately reviewed exact outer mount/export adaptation and actual
  consumer-size synthetic evidence. No inflated claim about host-wide
  storage or arbitrary producer memory.

**All final authority fields remain absent/HOLD.** Current source
refuses before any mount or command. No environment/dispatch input can
enable it. Actual corrected relay, consumer storage and final exact
protected source review are separate requirements; then separate
coordinator authorization is needed. This source-only draft never
dispatches or changes any production gate.

## Cheap offline controls

Run (from the new Bind worktree, with the exact new Mesh worktree):
```sh
export M17_MESH_SOURCE=/Users/andreyyurlov/.t3/worktrees/mesh-lang/bind-m17-derived-eq-contained-19adfd7d
python3 -B .audit/m17-contained/relay_adapter_controls.py -v
python3 -B .audit/m17-contained/consumer_controls.py -v
python3 -B "$M17_MESH_SOURCE/scripts/tests/m17-derived-eq-bind.test.py" QualificationContract -v
python3 -B "$M17_MESH_SOURCE/scripts/tests/m17-derived-eq-bind.py" "$PWD"
```
Retained output in offline-controls.txt. Two additional source-only
adapter controls import the exact audited shared code from immutable
local Git objects, exercise its schema/project_digest/Session.validate
with deliberately synthetic ledger fixtures (no Session.run/ack, no
target execution), and reject plan/state/record/owner/abnormal tampering.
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
