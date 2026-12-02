# Central outer invocation boundary — source successor, HOLD for consumers

**Source-only. Never merge or dispatch this temporary descendant.** #39
retains priority. No consumer compiler/test/build, installation, sudo,
mount, workflow activation, push, PR, or infrastructure work occurred.
The only local build was the authorized tiny std-only Rust synthetic
fixture using an already installed compiler.

## Historical authority (unchanged)

The two previous local refs, their sources/receipts, the registered main
workflow, and the earlier branch-specific workflow are unchanged:

- `diagnostic/containment-preflight-v1`:
  `a91cb81b64c73e5299aeca39aaae93ef02bc83ec`, actual synthetic run
  `46941306428`, 23 phases.
- `diagnostic/nested-relay-preflight-v1`:
  `cca93e5a6a385cd3803d12ceba2b796f27552bce`, tree
  `355784ce22bf10a18513fc345af8391b706eafc8`, actual independent
  synthetic PASS run [46951212277](https://github.com/snowdamiz/bind/actions/runs/46951212277),
  509 payload + status + manifest, 149 command records, 297 raw streams,
  18 main scenarios + detached teardown, 17,739,154 sealed logical B.
  [The previous local receipt](offline-controls.json) is unchanged.
  The coordinator's checkpoint and actual audit reported the 64 KiB /
  128 KiB / 16 MiB tier, exact 126 sequential + two concurrent full
  calls, exact output/exit, and owned pidfd/cgroup/mount cleanup.
  This was fixed synthetic evidence only. Namespace/privilege and
  concurrent timing were partly runtime assertions; scaled quota
  exhaustion and universally sticky pre-ledger startup were not proven.

The exact common contract remains the coordinator's
`nested-relay-contract.md`,
SHA-256 `e1d15ce9e5f1626444f6e99df537e237b3bff925e2fe1dc47df1be4e0854e63b`.
This successor is a direct descendant of cca93e5a. The earlier guarded
workflow bytes deliberately still name and hash **the earlier branch**,
not this successor; it is not an activation path.

## Narrow correction

Previously the relay's entrypoint constructed Session before it could
write its inner fault ledger. For example, a malformed plan SHA or
missing Python/helper could return a refusal without changing the inner
state; even a fully complete inner expected set could then still pass
an inner-only finalizer. No correction based solely on catching inside
Session can cover an interpreter that never starts.

[outer_adapter.rs](outer_adapter.rs) is the one shared test-only Rust
adapter, adjacent to the existing [relay](relay.py). The external
[outer_boundary.py](outer_boundary.py) creates and reconciles an
independent authority BEFORE any expected test invocation. Neither
label nor authority identity is obtained from the fallible startup
configuration that it watches.

- Supervisor holds the exact expected anchor bytes in its own authority
  (session canonical path, plan SHA, absolute interpreter/helper paths,
  sorted exact expected IDs). The anchor and records are outside the
  session directory, so a missing/malformed plan/state/lock cannot
  suppress outer evidence. Actual build/toolchain/harness and helper
  digests remain independently authenticated by the supervisor.
- Rust receives its already-assigned authority and call ID from the
  reviewed harness/owner. `guarded_output` creates an exclusive,
  synchronized start record before evaluating the startup closure.
  Unknown/duplicate ID, malformed config, failed spawn, error/refusal
  or acknowledgment failure trips the separate marker. No retry;
  ACK is only exact observed bytes/status reconciliation, never a
  second target launch. A genuine target exit 125 remains successful
  mechanical delivery only if exact ACK succeeds.
- A 256 B `records/trip` is allocated in advance, initially exact
  clear bytes. Failure overwrites it in place with bounded nonclear
  bytes and syncs: no new failure inode, no reset, and even a partial
  write cannot be accepted as clear. A first fault usually supplies
  the retained reason; simultaneous failures can race on which
  reason is recorded, but no writer ever restores clear. If the
  reserved record cannot be written/proven, the Rust process exits
  **126** (infrastructure refusal; not a recoverable test diagnostic).
  External owner must fail on process failure, absent/invalid record,
  or any incomplete/extra entry.
- Exclusive done record is created only after actual target delivery and
  ACK. An interrupted start or ACK with missing done cannot qualify.
  The finalizer verifies the anchor against its original independently
  retained bytes, exact record inventory and contents, exact clear trip,
  and only then reopens the exact expected inner session with its
  original plan digest. Outer and inner expected call sets must match.
  `Session.validate_inner()` is explicitly inner mechanical evidence,
  not a consumer seal. The qualification entry point is
  `OuterAuthority.validate_session()` after actual owner teardown.
- A consumer seal must retain these external anchor, trip and exact
  start/done receipts (or exact manifest-bound inventory of their
  canonical bytes), reconcile them with the external test/command
  ledger, and include independently required cleanup/identity evidence.
  No artifact can qualify from raw inner receipts alone.

For a future actual Linux supervisor, `OuterAuthority(..., writer=(uid,gid))`
requires a root-owned, non-writable authority ancestry, root-owned
0444 anchor, and separately runner-owned 0700 records directory. The
source checks this authority on create and validate. The root path must
be placed in an actually protected owner directory (not under a
runtime-writable ancestor) and independently inspected on the real
namespace. Local Darwin fixture mode deliberately does not claim
root ownership. The new owner path, mount and privilege configuration
have **not** run on Linux. The trusted first-party callsites must not
modify or recreate journals; this is not an adversarial sandbox.

Important residual boundary: if a caller bypasses the adapter entirely,
fabricates or loses the independently assigned authority before it
can be passed, or an external owner ignores a fatal harness result,
no inner helper can universally detect this. The external expected
invocation set, exact compiled harness identity, actual test process
outcome, and source coverage of every reachable launch remain mandatory.
The actual consumer must propagate a refused adapter or fatal process
failure as containment failure, never match it against expected
compiler diagnostics. Keep external independently owned cgroup cleanup
on timeout/failure, including any detached descendants; no claim that
a trip file immediately stops all concurrently in-flight calls.

## Local controls and closed arithmetic

Run (installed compiler only):

```sh
python3 -B .audit/nested-relay/outer_controls.py \
  "$HOME/.rustup/toolchains/1.100.0-aarch64-apple-darwin/bin/rustc"
```

[Actual successor receipt](outer-controls.json) separately records all
18 earlier local synthetic controls and the following outer controls:

- Positive real Rust Command::output + exact ACK normal, genuine 125,
  signal 15; actual two simultaneous admitted/acknowledged calls.
- Additional malformed startup after **complete** inner ledger:
  duplicate and unknown IDs, both deliberately return outer success
  while independently tripping the journal; inner ledger still valid.
- Missing/invalid startup fields, wrong session and plan SHA.
- Real missing interpreter, missing or syntactically malformed Python
  helper; missing plan, malformed JSON with matching file digest,
  invalid plan schema, missing inner state/lock before admission.
- Missing/malformed outer anchor trips independently; missing/partial
  outer invocation receipts reject even when the inner ledger
  completed. A one-byte partial write to the reserved trip rejects
  despite complete valid inner records; unavailable reserved trip
  returns actual 126 and no qualification.

The target/source provenance now binds both fixture.rs and
outer_adapter.rs. The previous local evidence is intentionally
untouched. The pre-existing actual detached-owner source remains
unchanged in behavior and is not executed on Darwin. No new Linux
receipt is represented by this run.

The inner 64/128 KiB/16 MiB lane is unchanged. Outer marker schema:
one bounded anchor (64 KiB), one reserved fixed 256 B trip, at most two
256 B markers per expected ID. Synthetic profile max 132 calls yields
264 markers, plus anchor/trip, at most 133,376 logical bytes by that
conservative formula; allocated inode/pages, extra export/manifest
members, fsync behavior, concurrency and external storage capacity are
not proven at this larger inventory. Include and reserve these explicitly
before any actual hosted correction or consumer plan. Do not borrow
from the raw/proof budget, ignore manifest member caps, or claim the
old 509+2 member receipt already covered these markers.
The new adapter does not extend the measured hard bounds to arbitrary
interpreter/helper startup or arbitrary descendants; startup executable
and source are reviewed fixed first-party paths. The current relay and
adapter still have a fixed 64 KiB stream profile.

## Exact consumer seams (description only; all HOLD)

Use **one central** adapter and relay, not one copy per consumer.
An externally reviewed owner must materialize the exact expected
IDs, authority root and immutable plan prior to test execution; verify
source commit/tree, locked dependencies/toolchain, actual built
compiler and harness absolute path/hash, helper/interpreter path/hash,
readonly ready volume, namespace and external owner. Never derive
authority/label by parsing the potentially failing relay config:
call `guarded_output(authority, expected_id, || { ... Startup ... })`
at the actual Command::output call boundary. Parse startup inside
the closure. The compiled-in real CARGO_BIN_EXE_meshc remains actual
target. Match original argv order/argv0, effective allowlisted env
(including deliberate env_remove), cwd and project identity. No lossy
path conversions, shell, implicit PATH substitution, fallback or
unchecked custom argv0. The subsequent correction branch extends
Startup with an explicit absolute cwd; run and ACK both set the
original Command's exact current_dir (or authoritative resolved
harness cwd when inherited) and the inner plan checks it.
The actual command's effective env must be reconciled to the
external plan before entering the closure; inner target exec uses
only the plan env, not an unknown inherited environment.
ACK exact bytes, length, status/signal before
returning the original Output to **unchanged assertions**.

- List.any source plan `5543135f1c87cdb1850e3b018607e5dfa2213d38`,
  78 calls across six tests (12/26/20/7/10/3). The exact
  `compiler/meshc/tests/e2e_laws.rs` list/on_cli and semantic direct
  .output paths must each use the expected call IDs, full argument
  permutations and backend/z3/lean/env_remove authority; the reviewed
  expected ledger (including 68 top-level commands) stays intact.
  Its proposed execution tier equals synthetic 64/128 KiB and
  one 16 MiB **shared** raw lane for nested and duplicated outer
  output, but execution file/scratch/inodes 256 KiB/16 MiB/4096,
  memory/swap/pids 2 GiB/0/64, known scalar proof 256 KiB,
  metadata/status/manifest 16/256/512 KiB, upload 64 MiB,
  separate much larger build envelopes and longer timeouts.
  These are not measured by the prior synthetic run. No compiler
  run until exact preflight and consumer integration gates pass.
- V4 source `bb1bb73530e798b1727a7146208b94ca8c7937d7` / held
  adapter preparation `09cb1892dd6f76dda258a196d438f647103203bd`:
  all 32 planned CLI calls (16 positive /16 refusal), in
  `compiler/meshc/tests/support/m17_project_replay_cli.rs`
  `run(receipt,name,cmd,success)` → `invoke_cli`. Use receipt name
  not a runtime counter; keep Receipt::bytes/status, every compiler
  assertion, canonical reviewed v4 artifact and nine nonreturn
  proof-generation reservations. That consumer's
  `m17_receipt_limits.rs` constants are 256 KiB stream, 512 KiB
  command, 16 KiB metadata, 64 MiB PROOF logical allowance; prior
  planned 124 raw files/35,868,986 logical B. These broader logical
  limits need separately reviewed central parameterization and
  actual kernel file/allocated/inode controls, not the 64 KiB
  synthetic profile or the older 24 MiB upload acceptance.
- Derived Eq exact held adapter `308d4cf49b9bd4588a22db8370223ae6602801a3`
  (tree `f858a3aa97044eb1695876c5021eac65e5a08cb3`), not its earlier
  3ad74f7 precursor. All ten calls through the three-argument
  `compiler/meshc/tests/e2e_context_derived_eq.rs::verify(root,args,invocation)`.
  Existing invocation ID is the assigned slot; preserve the explicit
  diagnostic current_dir(root), frozen project and separate proof paths,
  30 KiB combined nested consumer envelope, normal test branch and
  original assertions. Replace the current handwritten run/ack with the
  common central guard (never use ordinary direct fallback when required).
  Its preserved broader outer diagnostic capture helper historically has 2 MiB/3 MiB
  stream/command, 12 MiB qualification + 4 MiB workflow raw,
  8 MiB proof retention and 32 MiB upload. Do not infer nested
  compiler/build or scaled proof filesystem qualification from the
  fixed synthetic lane. The exact three-source hypothetical build,
  source identities, law inventory, canonical artifact and scoped
  env are separate and held.

Across these callsites, original tests create temp projects with
mutated inputs and canonical proof output paths inside projects.
Review exact context for each call: external plan must bind canonical
working project path and reviewed input projection/digest before and
after, including contextual mutations, baseline, env removals and
toolchain paths. Any designated output projection must be exact and
separately bound to owned scratch, full logical/allocated and
cumulative proof admission, retained path/name/hash and required
proof inventory; never hide an unexpected input/output in an
exclusion. The fixed synthetic relay currently permits one known
proof file in separate scratch; no claim that it covers multi-proof
compiler generation or their larger logical profiles. Preserve
canonical proof bytes and original assertions. Reserve nested
raw, duplicated outer output, marker logical/inode/allocated
allowance, proof, status and manifest in a single externally checked
accounting plan. Parameterize the central profile only in a separately
reviewed, actually measured successor. No per-consumer relay fork.

## Next gate

Fresh independent source/protected-boundary review of this exact local
successor, including the two-ledger contract, reserved trip write/fatal
failure behavior, source callsite coverage requirements and no
qualification API bypass. Decide after that review whether a separate
narrow, explicitly authorized actual Linux correction preflight is
needed (root-protected immutable anchor and writable record separation,
additional marker capacity, malformed startup, concurrent expected
and refusal cases, external teardown, actual sealed records).
The existing workflow remains unmodified and cannot authorize one.
All consumer executions/builds and larger resource profiles remain
HOLD; no change to compiler or acceptance.
