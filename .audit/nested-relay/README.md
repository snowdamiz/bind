# Nested test subprocess relay — local synthetic PASS; hosted HOLD

**Disposable source only. Never merge. No push, PR, dispatch, normal
toolchain producer, Mesh compiler/build/test, installation, credential use,
service, container, or vulnerability work.** Local compilation used only
an already installed rustc to build the tiny std-only first-party fixture,
as specifically authorized. The old containment ref is unchanged.

Contract read from coordinator checkout `nested-relay-contract.md`, SHA-256
`e1d15ce9e5f1626444f6e99df537e237b3bff925e2fe1dc47df1be4e0854e63b`.
Parent is exactly `a91cb81b64c73e5299aeca39aaae93ef02bc83ec`, tree
`361918f94ebcbec505b14ace3cb8eb3b62195326`; protected previous branch
`diagnostic/containment-preflight-v1` remains there. Coordinator reported
independent actual small synthetic PASS run `46941306428`, 23 phases,
63 sealed members, including detached membership/cleanup. That result
does not qualify this scaled relay or actual consumers.

New local branch: `diagnostic/nested-relay-preflight-v1`.

## The lever

- [relay.py](relay.py): exact plan-bound invocation and caller acknowledgment,
  locked ledger/reservations, bounded two-stream capture, artifact/cwd/env
  identity, scaled flat atomic receipt seal. No shell, PATH command lookup,
  compiler implementation, or transparent binary/path replacement.
- [fixture.rs](fixture.rs): one tiny standalone std-only source for an actual
  Rust `Command::output()` caller and bounded synthetic byte-writing target.
  The target is the actual built fixture binary, not a compiler mock.
  Binary stdout/stderr contains 0xff and NUL respectively. The caller
  receives exact output via real Rust buffers, then acknowledges both
  bytes and the Unix exit/signal status via bounded stdin to the relay.
- [relay_controls.py](relay_controls.py): repeatable local/hosted actual
  Rust controls, exact predetermined member inventory.
- [hosted.py](hosted.py): external Linux-only supervisor. Imports the
  **unchanged** proven a91cb81b `Owner`, `Scratch`, mountinfo, statvfs,
  admin and collection helpers; the scaled launch/mount profile is
  intentionally separate. No monkeypatch or prior ref changes.
- [offline-controls.json](offline-controls.json): actual local Rust
  control summary including tiny source, compiler version/digest and
  resulting binary identity. Temporary fixture path is historical,
  not a reusable actual compiler.

The wrapper contract is explicit:

```text
<absolute-python> -I -B <absolute-relay.py> run <session> <plan-sha256> <call-id> <absolute-target> <exact-argv...>
<absolute-python> -I -B <absolute-relay.py> ack <session> <plan-sha256> <call-id> <observed-exit-or-negative-signal> <stdout-len> <stderr-len>
```

Ack stdin is exactly the stdout bytes followed by stderr bytes, then
EOF. The caller returns its original Output only after successful ack.
Run refuses with status 125 and a fixed NESTED_RELAY_REFUSED token, never
a compiler diagnostic; a genuine target exit 125 is still delivered and
acknowledged as that exit. Timeout, overflow and refusal are separately
classified in the ledger; no raw truncated diagnostic is sent to Rust.
The external finalizer rejects any fault or unacknowledged invocation even
if libtest reports success. A missing or canceled receipt is nonqualifying.

The immutable plan binds canonical absolute executable, exact SHA-256
and provenance file (source/toolchain identities), exact argv, effective
allowlisted env and cwd; each named context binds a specific project
digest. Hash actual target bytes and the provenance/input before and
after each invocation. The actual synthetic fixture checks its project
input and env marker. Independent external cleanup and the final
target/provenance identity are necessary; the plan is not a substitute
for authenticating a real build.

## Reservation and resource boundaries

| Limit | Synthetic profile |
| --- | ---: |
| Per stdout/stderr retained prefix | 65,536 B |
| Per invocation | 131,072 B (may specify smaller) |
| Shared cumulative nested lane | 16,777,216 B |
| Bounded proof admission | 65,536 B max; one known file per fixture call |
| Plan/state | 65,536 B each |
| Per-call metadata | 4,096 B |
| Upload, including status/manifest | 25,165,824 B |
| Upload reserved status / manifest | 65,536 / 262,144 B |

One exact private session lock serializes concurrent admission **before**
target execution. Each running or delivered invocation reserves its full
approved command total and nonrefundable proof allowance. Ack atomically
reconciles raw retained actual bytes and releases only unused reservation;
committed bytes and proof allowance never refund. Pending/refused/failed,
duplicate, unknown, missing, unacknowledged and interrupted state are
nonqualifying. There is no waiting for a smaller budget, retry of a refused
ID, or fallback to direct unbounded output. The planned metadata/receipt,
proof and raw allowances plus both manifests/status and plan/state fit
the full cap before execution. Atomic state replacement under the lock,
with leftover state.tmp rejected, keeps incomplete records from sealing.

The selector algorithm is the qualified a91cb81b remaining-allowance plus
sentinel pattern, with an explicit separate scaled 64 KiB profile.
This limits the actual Rust nested buffers; bytes already in pipes and
transient ack copies are not claimed to be kernel allocation ceilings.
The ack reads at most the two recorded stream lengths and a sentinel.
No duplicate raw outer output is emitted by the synthetic Rust caller
(only a small exact status line). A real diagnostic must reserve outer
test output/duplicate-log allowance from the shared lane or account for
it in the same exact external budget, not grant another 16 MiB.

For hosted runtime, the external owner enrolls before exec, drops
uid/gid/groups, inherits hard/soft 64 KiB file and zero core limits,
and uses the previous 64 KiB/32-inode scratch tmpfs for proof/gate/child
readiness. Relay checks the actual cgroup, mount namespace, scratch,
target and receipt filesystem devices against the owner descriptor;
external host alone kills the owned cgroup and verifies empty/removal.
Direct child waits are not a substitute for descendant teardown.

New actual hosted preconditions (all fail closed):

- Disposable standard x64 Ubuntu 24.04 GitHub-hosted VM, exact scoped
  workflow, first attempt, case-sensitive repository/ref/commit identity.
- Existing directly installed rustc in
  `$HOME/.rustup/toolchains/stable-x86_64-unknown-linux-gnu/bin/rustc`;
  require executable and record actual version/digest before/after the
  only tiny standalone source build. No rustup invocation/install,
  Cargo, lockfile, dependencies, network fetching or Mesh build.
- Noninteractive sudo and util-linux unshare/mount/umount available;
  private mount namespace distinct from PID1, actual writable unified
  cgroup v2, cgroup.kill, pidfd and 4096-byte pages. Previous proven
  ownership machinery is reused; scaled runtime is not yet proven.
- Mount actual 8 MiB/16-inode target tmpfs, copy the actual built fixture
  bytes and provenance then remount read-only, exec-capable, nosuid/nodev;
  check exact device, capacity, flags, digest. No path interception.
  Dedicated 24 MiB/2048-inode noexec receipt tmpfs independently bounds
  live allocated staging/state/receipts. Actual capacities and mountinfo
  are receipts; logical retention/reservations are distinct.
- After each runtime suite external cgroup cleanup; the harmless Rust
  detached child uses a separate session and fixed sleep, verified live
  PID/pgrp/sid, membership and pidfd exit by exact prior Owner code.
  Mounts must be unmounted and absent before final published directory.
  The known private export/staging copies live outside scratch and are
  each capped by the full receipt limit (not represented as scratch).
  Only final complete manifest-bound directory is eligible for upload.
  On interruption, independently reserved exact HOLD status file only;
  absent artifacts or hard VM termination are nonqualification.

Official sources: [runner image Rust inventory](https://github.com/actions/runner-images/blob/main/images/ubuntu/Ubuntu2404-Readme.md)
lists Rust/Cargo/Rustup preinstallation; [GitHub hosted runner reference](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
documents disposable VMs/passwordless sudo. [Linux tmpfs](https://docs.kernel.org/filesystems/tmpfs.html)
and [cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html) document
the mechanism, not this actual runner's acceptance. [Rust Command::output](https://doc.rust-lang.org/std/process/struct.Command.html#method.output)
collects both streams; its buffers are the boundary under test.

## Local actual controls

On Darwin arm64 use the already installed rustc directly, not rustup:

```sh
python3 -B .audit/nested-relay/relay_controls.py local \
  "$HOME/.rustup/toolchains/1.100.0-aarch64-apple-darwin/bin/rustc"
```

The local run does not sudo, mount, use cgroups or spawn the detached
fixture. The ordinary Rust caller/target build is small and temporary.
Positive actual output: exact binary streams, exits 0/17/125, signal
15, exact 64 KiB each stream, retained canonical 4096 B proof.
Negative actual caller outcomes: stdout +1, stderr +1, smaller combined
command boundary +1, timeout, sequential+concurrent cumulative admission,
concurrent over-reservation, proof budget exhaustion, duplicate/unknown
IDs, missing invocation, missing/extra raw member, omitted ack, wrong argv,
wrong target SHA and wrong project SHA, and actual fork interruption in
private staging. Every refusal has outer success deliberately, while the
external ledger refuses seal. The actual cumulative case has **126
sequential full invocations plus two simultaneously reserved full
invocations**, exact 16,777,216 retained bytes, then a one-byte additional
reservation refused with zero target launch. No synthetic success is a
Mesh qualification.

The hosted expected inventory derives from `expected_suite()` (18 main
scenarios including the partial-seal positive control, plus one detached
owner scenario); exact 509 raw members and 2 final manifest/status files.
Actual all raw streams and command/plan/state/hold receipts, owner
identity/scratch/mount state and final cleanup are separately reviewable.
The synthetic outer final seal deliberately includes expected-negative
case ledgers as **negative probe evidence**, never seals those individual
sessions as successful consumers. A successful bounded consumer must use
`Session.validate()` after external owner teardown, then exact inventory
and cleanup-bound export/seal; no positive session with a fault seals.

## Actual consumer integration — source description only; HOLD

Read the exact approved/held seams; no consumer repo changes:

- List.any plan `5543135f1c87cdb1850e3b018607e5dfa2213d38` (78 calls):
  `compiler/meshc/tests/e2e_laws.rs` helpers `on_cli`, `list`,
  semantic helper direct `command.output().unwrap()`. Existing exact
  six test counts 12/26/20/7/10/3; use the existing expected ledger,
  stable explicit per-test and per-call IDs at every actual output
  boundary (not just wrapping outer cargo/libtest). Preserve every
  assertion, authored/refusal permutation, env_remove and backend.
- v4 `bb1bb73530e798b1727a7146208b94ca8c7937d7` /
  held consumer prep `09cb1892dd6f76dda258a196d438f647103203bd` (32):
  `compiler/meshc/tests/support/m17_project_replay_cli.rs`
  `run(receipt,name,cmd,success)` and `invoke_cli` are the narrow seam.
  Pass the existing receipt name to the opt-in relay. Do not bypass
  `require_ordinary_test()` until exact authority, scratch and receipt
  integration independently qualify; preserve Receipt::bytes/status,
  nine proof-generation reservations and all existing assertions.
- Derived Eq held `3ad74f7ccb6dccae50f45a437b4c1e9f87a910d4`:
  `compiler/meshc/tests/e2e_context_derived_eq.rs::verify` already takes
  invocation ID and opt-in relay target env seam. Bind the actual
  compile-time `CARGO_BIN_EXE_meshc`, explicit session/plan identity
  and exact argv; replace only the diagnostic branch capture with the
  wrapper+ack, retain normal tests and refusal/identity assertions.

The minimal diagnostic-only adapter is the real caller pattern in
`fixture.rs::caller`: preserve the original Command's program/arg order
(from get_program/get_args), exact effective allowlisted environment
and env_remove, and current_dir (resolve inherited cwd explicitly).
Construct a Command for the **absolute** relay interpreter/helper,
pass unchanged actual compiler path and arguments, and call output.
Check both lengths and acknowledge the actual exit/signal and exact
raw bytes before returning Output to existing assertions. If relay/ack
refuses, panic with the separate containment failure, never translate to
V0002 or another compiler diagnostic. A required diagnostic cannot take
the ordinary direct output fallback for a single call. Require all planned
IDs complete and no unexpected/duplicate actual call; source review
must check every reachable spawn and exact built harness identity. No
compiler/proof behavior change.

Existing test fixtures have dynamic temp paths, per-call mutated input
trees and canonical proof paths. Materialize canonical private actual
project paths and exact contexts from the reviewed ledger, including
different digests for each mutation. This helper presently projects the
entire bounded input tree and permits a **single known proof file** in
separate owned scratch. An actual consumer must review a narrower
explicit input projection and separately exact output/proof inventory
where a test writes canonical artifacts inside its project, retain the
same proof contents and assertions, and qualify its separate larger
scratch/file/proof/receipt caps. Do not silently exclude paths, move
canonical outputs in a way that changes the test, accept unbound runtime
paths, or assume the small proof reservation bounds compiler generation.
Consumer-specific environment/toolchain/source/harness and outer output
budget are likewise separate. If any seam cannot be wired without
changing acceptance, remain HOLD. The two output volumes and new 64 KiB
file profile must themselves pass actual synthetic audit first.

## Dispatch hold

Temporary workflow replacement uses the existing registered manual
Mesh-toolchain slot on this descendant only; no normal producer,
push/PR/call trigger. Explicit expected exact head, fixed parent/tree,
seven-file delta, previous helper and new executed source hashes,
first-attempt exact scope; only the standalone fixture build and
synthetic supervisor. No changes to main, prior exact ref, task code,
or acceptance. Fresh independent protected-path Sol review and
coordinator authorization before a single disposable hosted dispatch.
Then independent actual receipt audit (namespace, target identity,
exact Rust raw bytes/exit, all ledger rows, capacities, cleanup and
manifest) before any consumer-specific source/workflow approval.
No rerun or permissive fallback on unavailable capability or invalid
receipt; no compiler or consumer qualification follows from this branch.
