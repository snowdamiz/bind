# Synthetic diagnostic containment preflight — HOLD

**Local source only. Never merge this branch. No push, dispatch, PR, compiler,
database, container, live service, dependency installation or credential work
was performed.** Queue remains 9; #39 has priority. This branch does not add a
queue entry or authorize any held diagnostic.

## Contract and preserved sources

Read and verified the SHA-256 of the coordinator's read-only contract:
`1ec3961e27b6d0f2d10741cfba09e8cabaf0e303abdf6f64df3a88bd88152657`
(`t3-667af65e/.build/plan-coordination/diagnostic-containment-contract.md`).

| Preserved input | Exact identity | Containment issue addressed by this preflight |
| --- | --- | --- |
| #59 R3 hold | `4f48c9cadc797b70652c7846457ac3c8eed5805c`, `.audit/pr59-r3/` | Nested capture bypass, multiple allowed file writes, detached owners, absent receipts. Previous lane bounds: 512 KiB/stream, 24 MiB raw, 4 MiB proof scratch, 48 MiB upload. |
| T2.1.3 lexer laws draft | `a762994acb206232dc50039661f90818daffc443` | Direct capture at 1 MiB/stream and 96 MiB raw; proof file limit 16 MiB/64 MiB retention did not bound nested capture or aggregate generation. |
| Derived Eq bounded draft | `91bbe40306e1eb7ae88a505224ebc5255da18f68`; referenced Mesh composition `16369962101e67322895154f2037f013b655d0b2` | Read exact `scripts/tests/m17_bounded_capture.py` and `m17-derived-eq-bind.py` from the existing coordinator Mesh checkout. Stream 2 MiB, command 3 MiB, qualification 12 MiB, workflow 4 MiB, proof retention 8 MiB, upload 32 MiB. Group stop, directory scanning, and pre-copy seal directory do not show containment of nested Rust/OS writes or interrupted publication. |

Pin and all task sources unmodified. Temporary branch
`diagnostic/containment-preflight-v1`, direct child of
`2808d0af50f51790d4e0a0f396e3d0a66fbff27a` (tree
`2afa708641fa40d34fd66f8f90e179fd38fabf14`). This is also the observed
local `origin/main`; no live registration/queue/release query was made.

## Mechanisms and actual preconditions

The standard, x64 `ubuntu-24.04` GitHub-hosted job is documented as a fresh VM
with passwordless sudo. The official runner image inventory lists Ubuntu
24.04, systemd, Python 3.12 and recent Linux kernels. These are **candidate
capabilities, not evidence of this job's configuration**. The image rolls,
and documentation does not certify a writable unified hierarchy, the
namespace, available mount privilege, cgroup.kill, pidfd, inode capacity, or
the exact runner image. The source requires all of these on the actual run.
No installation, alternative directory, process-group-only fallback, remote
command, system-wide controller changes, or other permission fallback.

Official primary documentation consulted:

- [GitHub-hosted runner reference: VM, Ubuntu x64 and administrative privileges](https://docs.github.com/en/actions/reference/runners/github-hosted-runners).
- [Published Ubuntu 24.04 runner image inventory](https://github.com/actions/runner-images/blob/main/images/ubuntu/Ubuntu2404-Readme.md).
- [GitHub Actions default variables](https://docs.github.com/en/actions/reference/workflows-and-actions/variables).
- [Manual workflow dispatch and selection of a branch](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow).
- [Linux tmpfs allocated-byte and inode limits](https://docs.kernel.org/filesystems/tmpfs.html).
- [Linux cgroup v2 process inheritance, populated state and cgroup.kill](https://docs.kernel.org/admin-guide/cgroup-v2.html).
- [Linux RLIMIT_FSIZE](https://man7.org/linux/man-pages/man2/getrlimit.2.html).

One checked-out, reviewed supervisor uses sudo -n with an empty environment
solely for its own mount/cgroup lifecycle. Known fixture children enroll
before executing, drop uid/gid and supplementary groups, inherit hard and
soft RLIMIT_FSIZE and zero core limit, and get a private cwd and
TMPDIR/TMP/TEMP/HOME. No arbitrary command entry point. The fixture never
calls sudo or accesses a service. This is resource containment for the fixed
well-behaved producers, **not an untrusted-language sandbox**.

| Bound | Exact synthetic value | Enforcement / scope |
| --- | ---: | --- |
| Logical file size | 16,384 B | Inherited hard and soft RLIMIT_FSIZE on actual nested stdout/stderr/temp and scratch writes. |
| Live scratch allocation | 65,536 B | Dedicated tmpfs size, 32 total inodes, 4096 B pages; statvfs and mountinfo verify distinct owned device, root, filesystem type, options and capacity. Kernel enforces, not monitoring. |
| Direct stream prefix | 16,384 B | Single selector owner, read at most remaining allowance + 1, shared reservation before retention. |
| Raw cumulative lane | 262,144 B | One ledger covering direct, concurrent and forwarded nested streams plus synthetic streaming-body reader. Sub-lane and command limits also enforced before retaining bytes. |
| Cumulative proof admission | 24,576 B | Known exact 16,384 B first proof admission, second refused before launch; deleting scratch does not refund the reservation. Distinct from live occupancy and logical byte retention. |
| Metadata / status / manifest | 8,192 / 4,096 / 16,384 B | Bounded reads before allocation/copy, atomic writes. Status and manifest allowances reserved inside upload cap. |
| Complete sealed upload | 524,288 B | Exact flat closed inventory, no symlinks, bounded copy/hash and manifest-bound status; cap includes actual manifest and status. |

The tmpfs only bounds allocated storage while files are live: sparse
logical lengths can exceed live allocation, and reuse can generate more
bytes over time. It does not bound logical receipt bytes or cumulative
production. The proof reservation is only valid for the known fixed
fixture. The selector bounds retention, not bytes already emitted into
kernel pipes or allocated inside a nested producer. The nested fixture
redirects to actual owned temporary files, then reads at most the file
limit plus one and forwards bounded prefixes. A mock streaming body reader
also uses only remaining allowance plus a sentinel; it is not an actual
native HTTP client or response header parser.

## Expected closed receipt set

`preflight.py:EXPECTED` is the immutable phase inventory; `CAPS` constructs
exact member names from it. Each command phase requires one bounded JSON
record and one raw stdout and stderr file (including zero-length files).
Concurrent streams are concatenated in child launch order, with each
child's length and SHA-256 in the JSON to permit independent splitting and
verification. Explicit positive and expected-negative cases:

- exact mount identity, refusal on ordinary unmounted directory, inherited
  uid/gid/groups, cwd/temp, per-file and core limits;
- exact nested stdout/stderr, oversized stdout, oversized stderr each
  independently returning EFBIG (fixture rc 42), actual retained lengths,
  allocated blocks and exact prefixes;
- five simultaneous dense 16 KiB writers released at a readiness gate on
  the 64 KiB filesystem, at least one ENOSPC (rc 43); sparse logical 80 KiB
  with zero allocated bytes, EFBIG at per-file boundary and logical
  retention refused; inode exhaustion with fixed small entry count;
- exact direct prefix, stdout overflow, stderr overflow, two live
  concurrent children at exact total and over total, sequential shared
  sub-lane at 12 KiB then exact remaining 8 KiB of a 20 KiB limit;
- independently sessioned harmless sleeping child with different
  PID/session/group, exact cgroup membership/ownership and pre-kill
  live state, then pidfd exit and empty cgroup removal on overflow, timeout
  and ordinary nonzero exit;
- deterministic bounded streaming-body mock, first proof receipt retained,
  separate cumulative second proof admission refused before launch;
- receipt ledger negatives, including missing phase/receipt, unexpected
  receipt, symlink, refused/skipped/failed/missing state when success is
  required, unverified cleanup, oversized metadata before copy, reserved
  manifest/status cap, actual first-party fork interruption during partial
  copy and after complete staging but before rename, then exact complete
  manifest verification; final unmount and absence.

Success requires every expected phase and every expected receipt with no
missing or unexpected files. The negative probes succeed **at observing the
exact refusal**, not at qualifying a failed underlying command. A refused
admission has state `refused` and zero launches; failure markers have
explicit failed/skipped states, reasons and cleanup status. Each phase is
executed or explicitly missing/skipped; no partial phase set can qualify.

Only the private staging directory is populated before the final rename
to the fresh `sealed` sibling. `status.json` and all 61 exact raw member
files are bound by the manifest (63 final members including status and
manifest); the status is synthetic only and `qualification: false`.
The workflow's default reserved HOLD marker is generated independently
before checkout. A supervisor error atomically replaces it with bounded
phase/status information when possible. Only the exact marker file is
uploadable on failure, never its containing directory or staging. An
abrupt cancellation may prevent any upload, and an absent, failed,
incomplete, mismatched or canceled artifact is nonqualifying. The job does
not promise cleanup after VM kill: the actual hosted receipts must show
all owned cgroups empty/removed and the exact mount unmounted. No service
lifecycle is claimed by a harmless sessioned process fixture.

## Offline receipt and review

On Darwin arm64, Python 3.13.16, run:

```sh
python3 -B .audit/diagnostic-containment/controls.py
```

Actual stdout: [offline-controls.json](offline-controls.json). Repeated
three more times, byte-identical. The controls only run ordinary temporary
files, bounded direct/nested Python writers, body mock and fork-exit
receipt fixtures. They verify 16,384 B nested retained stdout/stderr at
EFBIG, cross-command 12,288 + 8,192 B accounting, two simultaneous direct
writers capped at 20,480 B, 16,385 B read with 16,384 B retained, expected
receipt omissions/state refusals, oversized logical metadata rejected
before copy, and both partial/complete unpublished staging interruptions.

Also: Python AST parse, YAML parse and bash -n on all workflow shell
steps; guard-only synthetic event check exact input passed (HOLD marker
only), rerun, case mismatch, wrong commit, self-hosted runner and push
event refused before marker. No actionlint installed. These are local
source/offline checks, not GitHub workflow or Linux kernel validation.

## Coordinator handoff; do not dispatch from this thread

The local `origin/main` snapshot has `.github/workflows/mesh-toolchain.yml`
with the manual event, as did the preserved diagnostic inputs. GitHub
documents selecting a non-default branch on an existing registered manual
workflow; actual live registration and exact selected branch's input
schema were **not** queried with credentials. The temporary replacement
retains the slot and name, only one synthetic job, only workflow_dispatch,
no producer, reusable call, push or PR trigger; the other local workflow
push triggers are main-only. Checkout and upload actions use the exact
existing pins. It requires exact reviewed head input, repository ID,
first attempt, branch, workflow ref and case-sensitive scope, matches the
event input to the workflow/checkout SHA, authenticates the exact base
parent/tree and seven-file delta, and checks the four executed Python
source hashes before privileged work.

1. Keep this exact local commit/ref. Fresh independent Sol protected-path
   source review is required. Do not merge or promote it; no branch/policy
   change on main. The coordinator must confirm the live workflow slot
   accepts the explicit branch/input and that the exact candidate is
   authorized, and drain/prioritize #39 before spending capacity.
2. If independently PASS and specifically authorized, the coordinator
   alone may publish the temporary ref and attempt at most one manual
   dispatch with expected_head equal to the reviewed commit; no rerun or
   substitute producer. If the slot cannot be used without starting the
   producer or requires a new protected main policy, keep HOLD.
3. Fresh read-only audit of the actual raw hosted receipts and workflow run
   identity. Check manifest exact inventory and byte sums, all phase rows,
   expected prefixes/returncodes, mount identity/capacity, file logical vs
   allocated bytes, cgroup membership/pidfd/empty removal, final unmount,
   and sealed directory selection. A synthetic run can qualify only the
   observed mechanisms on that exact runner and source.
4. Only after that, separately adapt and review each consumer. #59 needs
   nested PG/ClickHouse/container and actual native HTTP relay boundaries,
   exact owned disposable service teardown, and immutable publication
   assertions and law/proof inventory. T2.1.3 needs each nested checker,
   toolchain identity/metadata, proof generation and replay boundary and
   exact ten-law/trusted control ledger. Derived Eq additionally needs
   actual nested Rust E2E/compiler capture, proof admission/retention,
   exact three-source identity and complete expected command/receipt
   ledger. Keep the distinct build/input storage allowances out of the
   proof scratch bound and qualify them separately; do not infer arbitrary
   build containment from this small synthetic scratch mount. No actual
   compiler/service/PR qualification or law-status transition follows.

**All three diagnostics remain HOLD.**
