# T0.4.5 — deployment rollback recovery

**Status: offline source recovery and disposable process regression only.
The real staging gate is not run / not passed.**

Recovered the deployment slice of `6459afa`, adapting the historical
dual-slot/per-service-link machinery to the current #24/#25/#48 staging
contracts. The two roles are gateway (one origin slot and loader shard 0)
and API (one origin slot, trusted worker and sandbox worker). All placed
processes use one atomic host-wide `current` link to an immutable release.
There are no service/config changes, proxy, extra origin ports, or
simultaneously active origin slots.

The source requires full artifact hashes, exact Bind HEAD / recorded Mesh
gitlink, immutable manifest identity, per-host locks, a full-rollout API
reservation, and preflight state-generation checks. Live execution
requires independent, release/host-specific trusted image/artifact
provenance, native TLS/runtime/credential/drain evidence and an actual
trusted host gate. An example inventory, arbitrary marker file, synthetic
fixture, missing or stale evidence, or wrong artifact bytes cannot
authorize it. See [the deploy contract](../../infra/deploy/README.md).
The qualified native verifier and independently authenticated CI evidence
producer do not yet exist here; they are explicit blocking handoffs.

## Focused regression

The tests package the actual generated synthetic executables and compare
on-disk SHA-256/size/manifest identities; all started processes are
temporary loopback HTTP children of a fake systemd supervisor. No Mesh
build, real unit, credential access, SSH, actual remote deployment,
installation, cloud change, or destructive disk operation occurred.
There is no mocked claim of staging readiness.

At the start of testing, this recovery checkout recorded Bind
`cb8a5432503a5bc86d33648f74f2c75d41a70872`, Mesh gitlink
`61f423a8a32eff8ab929df84c10411b17e5ff088`, and a dirty source tree.
The fixture uses that actual Git identity and **synthetic** mode; the
historical Git pin is not a current qualified native compiler receipt.
Release activation requires the exact committed integrated pin and
independent qualified provenance.

In addition to the direct tests of the Python contracts, the process
checks exercise: exact host sets and release-specific HTTP response;
all old SIGTERM stops before new starts; canary ordering and migration
once per deploy; automatic rollback on boot crash, unready second unit,
late host failure, mid-watch crash, excess 5xx and P99; manual rollback
without down migrations; critical rollback failure with pending journal;
failed initial activation; archive tamper and unsafe paths; stale Bind
SHA and Mesh gitlink; tampered rollback target; coherent rehash of replaced installed bytes and immutable ID replay; unplaced active shard;
preflight generation mismatch; host/controller/reservation locks;
migration failure; synthetic/live boundary and qualification refusal
(missing, stale, tampered, untrusted document or missing hook).

The attempted `t3 fork-exec` returned exit 75 because this cloud
environment's disk is not forkable. Only the narrowly scoped synthetic
deployment regressions (not a repo-wide test suite or build) run locally.
**Observed: 14 distinct scoped regression tests passed.** After early
runs exposed a too-short one-second synthetic startup deadline under
process contention, the fixture deadline was increased to five seconds
and duplicate systemd status queries were removed. The 13-test regression
then passed when run as independent `unittest` cases with three workers
(`Focused synthetic regression: 13/13 passed; failed: []`). A subsequent
three-case focused run against the final guard changes passed in 6.065
seconds, including the new rehashed-installed-release/immutable-ID replay
control and repeats of the mode/gitlink and independent qualification
controls. The complete scoped regression can be reproduced sequentially
with:

```sh
python3 -B -m unittest discover -s infra/deploy/tests -v
```

Final AST parsing of both entrypoints and every deployment Python source
also passed. For inspection, the final packager produced this separate
temporary synthetic `gate-receipt` bundle; these are hashes of the
actual generated fixture executable bytes, not placeholder release hashes
or native qualification:

| Artifact | SHA-256 |
| --- | --- |
| `api` | `e749d4cf44106ad57607797ae9ea19daaf0ae37a96fa7378a416823539362778` |
| `gateway` | `403de48804ab50afa32f504631a70f5e45c5185deec667f4a7137eb4b780a761` |
| `loader` | `59ad6bed3053d504a26d680b98a788e87384a41b47196a2a838005cb76d2ed54` |
| `worker` | `94664163c1e07a1465fde37bfa066bb243d50fe4a6348bbdea35d02aa53cb6dd` |

Its manifest hash was
`1e5aaea9cb689ecb53c381a1a73eb2f403380fcbbdb726ba24cdba79f4e3b076`;
it recorded the Bind SHA and Mesh gitlink above with `git_dirty: true`
and `mode: synthetic`. All fixture hosts/processes and temporary
bundles were cleaned up. The historical source pin is evidence only of
the local Git identity, not the newest integrated native qualification.

## Required staging acceptance still outstanding

The plan's check is “A deliberately broken build rolls back by itself on
staging.” It is **not met**. Founder-approved hosts and health endpoints,
native Mesh TLS/credential consumption and origin drain, shard lease and
durable Jobs drain, the release-specific verified build-image/CI chain and
actual forward-only migrations must first be qualified. Then the real
five-minute watch, direct-origin release checks, full host rollback and
audit receipts must pass. No operator marker or fixture result substitutes
for that run.


## Current combined-tree synthetic regression (2026-12-02)

Source commit: `ef35dcb314f6405ee5ed4c725e753e976cd61a2d`.
Integrated Bind main: `a823f9f` (#21); includes the prepared #25
credential-contract and host-configuration restack. The inherited Mesh
gitlink is `768c8edf54514d732982a986853ab7a8d55eeb86`.

The complete sequential deployment regression above ran in an isolated
Linux/amd64 container with networking disabled, using an exact source
checkout. All **14/14 tests passed** in 354.397 seconds. The log SHA-256 is
`3aa55dff6f7d7014de8773dd3fd1fb554ff34d01de0e809a63406a93de047340`; local receipt: `/tmp/bind-pr61-local-receipts.5WzORY/deploy-linux-run.log`.
The cases use synthetic release bytes, local fixture processes and a
synthetic systemd driver, not staging credentials or live hosts.

The preliminary macOS execution failed when the synthetic-directory
guard encountered the host's /tmp symlink to /private/tmp. The Linux
result does not weaken that guard and does not establish macOS fixture
portability or real systemd qualification.

Current staging acceptance remains **NOT RUN**. No live deployment,
native release build or host activation was performed.


## Staged parent R2 integration (2026-12-02)

The local restack `1a81348e611d828b40caa0c782d36a46db944b8d`
inherits the independently reviewed #25 R2 candidate
`fbf0f3f7eca6100d3d9136c371f06be06431ca9c` and the landed D19
pin `284e8485a86bb2f172521bd54f7b6b5b37135090`.
All deployment controller source, tests, workflow and prior gate
report bytes are unchanged from local qualified head
`51d5440863dd41f7d3ebb17021264aac8e220cdb`.
The exact parent-to-head task delta contains only the deployment
paths and gate report; ownership passes with shared. The 14/14
synthetic Linux result above qualifies that earlier source and
fixture, not a fresh combined parent run. Fresh hosted qualification
and independent review remain required after #25 lands.

## R2 local recovery — fenced admission and committed schema (2026-12-02)

**Scoped local implementation/consumer-contract regression: PASS.
Actual distributed authority and real staging qualification: NOT RUN /
UNAVAILABLE.** The prior API pipe lock is now fixture-only; it is not a
distributed authority. The R1 fixes are on
`t3/pr61-deploy-rollback-r2-local`, based on the preserved R1 source
`f2dbabc688d707988d9eb0a645b43ecdd3c52d54`. The exact tested code/README
commit is `a4a03c5c0413e21b2a7d4e2af38fd709ecb3f5c6`, with the R2 #25
parent `fbf0f3f7eca6100d3d9136c371f06be06431ca9c`, integrated main
`57a29987b7f7c0fbeffe8a441c89d424316bdf81` and unchanged Mesh gitlink
`284e8485a86bb2f172521bd54f7b6b5b37135090` in its ancestry/tree.
The earlier Linux receipt remains intact; it qualifies only its earlier
source.

- The installed privileged entrypoint selects fixed live paths and systemd,
  with no fixture/root flags. The disposable fixture is a separate test
  entrypoint. Canonical temporary roots also allow the guarded fixture
  to run on this macOS host without loosening the live boundary.
- Live install, migration, apply and rollback must obtain exact durable
  authority admission before effects. The reservation binds the whole
  ordered rollout plan, cluster and node incarnations, and a fence;
  node effects recheck the admission. Holder loss stops additional effects
  or compensation and never permits replacement while in-flight effects
  remain unresolved. Pending/locally committed journals correlate admissions.
- Migration uses both exact active release identities as well as the
  candidate, returns the committed ledger/compatibility receipt, and
  settles through authority. Each apply requires the receipt and verifies
  the committed schema/active-set permit at actual activation. Recovery
  and manual rollback independently require compatibility with the current
  schema; neither runs a down migration.
- Live watch is scoped to the two planned HTTP ingest routes and uses
  stable route/status and successful-accept histogram series; malformed,
  missing, wrong service, reset or insufficient series cannot qualify.
  Generic synthetic metrics remain confined to the fixture.

On a clean checkout of the exact source SHA above, using Darwin arm64
and Python 3.13.16, the following sequential scoped command completed
without a compiler build, container, live node, remote service, credentials
or host systemd modification:

```sh
python3 -B -m unittest discover -s infra/deploy/tests -v
```

**27/27 passed in 111.059 seconds** (the 14 inherited disposable process
controls and 13 new authority/lifecycle/receipt/metric controls).
The authority and live-boundary tests use in-process contract doubles;
the inherited processes use only disposable loopback HTTP listeners and
fake systemd. The additional tests establish consumer behavior, including
refusal before local mutation when authority is absent, lost in-flight
admission, stale incarnation/fence and reserved scope rejection, refusal
to infer settlement from disconnect, exact committed receipt and current
compatibility binding, and scoped metrics. They do not establish a
distributed authority implementation.

Local evidence:
- `/tmp/bind-pr61-r2-final.yUlmQQ/source.txt` records the clean tested
  source, Mesh gitlink and environment.
- `/tmp/bind-pr61-r2-final.yUlmQQ/scoped.log`, SHA-256
  `ea8f2374bffa337886957750bc5725ee3ace6021205d834226575ff93f43451c`.
- `/tmp/bind-pr61-r2-final.yUlmQQ/ownership.log`: track ownership PASS
  against exact #25 R2 with `shared` (the inherited workflow is protected).
  AST parsing of all 17 deployment sources/entrypoints and
  `git diff --check` passed. No CI qualification was run here.

The root-owned live `cluster-authority` adapter, authenticated current
cluster/node registry, durable linearizable admission/settlement and
reconciliation implementation, and actual migration ledger producer are
not available in this tree. The live path explicitly refuses mutation
without them. See the [contract](../../infra/deploy/README.md). Real
authority must qualify controller/holder loss at every admission and
effect boundary, node and cluster replacement, uncertain OS/edge/ledger
effects, and recovery without premature fence transfer. Native image,
TLS, credential/runtime, drain/lease/Jobs, workload metric producer and
forward-compatibility proofs remain blocking handoffs. Fresh independent
Sol review, final combined-parent/hosted CI qualification, and the actual
staging broken-build five-minute watch/rollback named check are still
required. T0.4.5 remains unchecked; no push, PR, merge or staging action
was performed.

## R3 local implementation restart — per-effect settlement and tag provenance (2026-12-02)

**Scoped synthetic and consumer-contract regression: PASS (35/35).
Live deploy authority, release qualification and staging check: NOT RUN /
UNAVAILABLE.** This is the fresh implementation restart after failed
independent R1 and R2 reviews, not a review verdict. Earlier sources
`f2dbabc688d707988d9eb0a645b43ecdd3c52d54` and
`6e2626391165e07980ff6c58d82ef7b24251d712`, their branches and receipts
remain intact. The R2 finding was that a failed/uncertain native hook reply
could trigger compensation inside the same admission despite the
successor-fence check; independent release-tag authorization was absent,
and adjacent histogram deltas could be inconsistent despite valid
baseline deltas.

New local branch: `t3/pr61-deploy-rollback-r3-local`, started at
`c80c20350d268609efcf70e555cec0ca106778e4`, which includes the staged
D19 #67 parent `0f908f712fede5210f9e9a60aacfa4cdd0a63156` (not landed
at handoff), above the supplied actual integrated main
`78ce31802bad97280b537a3c0ca20b655a88e86a`. No earlier branch was
rewritten. The exact clean tested source/contract commit is
`001f0a973e5b04043d2837435983f2e011f15ea9`, recording Mesh gitlink
`26acb0a048f590ed79d419cdee3caa04f71e621c`. This is not evidence of a
Mesh compiler build or qualification of that pin.

- Each host mutation now has an individually admitted, sequenced effect
  under the exact operation/host/cluster admission. External native
  and systemd command results are observations only. An independently
  committed, exact-effect terminal receipt is necessary before another
  effect, activation permit, compensation or operation settlement.
  A timeout, nonzero exit, malformed/unbound reply or lost settlement
  response cannot be treated as confirmed failure. The authority may
  reconcile an unconfirmed reply as terminal success (without repeating
  it) or terminal failure (potentially permitting compensation).
  Without independent evidence, even the same reservation cannot
  compensate. Partial local journal/link mutation failure also freezes
  rather than assuming durable state. Individual terminal failure is
  not by itself a settled host rollout.
- The existing independent, trusted main build-image attestation is
  still required. Activation/migration preflight additionally requires
  a distinct trust-root release-tag attestation binding an authorized
  concrete tag, exact tag target Bind SHA, successful tag build,
  full release identity/four artifacts, and that immutable image and its
  attestation. A staged upload is not activation authorization.
  No tag, release, workflow run, or qualification document was actually
  produced.
- Live gateway watch checks each consecutive successful-accept
  histogram delta for cumulative consistency and agreement with that
  route's success counter, in addition to the original baseline and
  route-specific SLO checks. The synthetic metrics path is unchanged.
- The missing-authority refusal, privileged/synthetic separation, full
  active-set migration receipt, schema recheck and existing controls are
  retained. See the revised [consumer contract](../../infra/deploy/README.md).

A preliminary focused invocation was rejected by Python for a malformed
parenthesized test context statement; it was corrected before the final
source commit. On clean `001f0a973e5b04043d2837435983f2e011f15ea9`,
Darwin arm64, Python 3.13.16:

```sh
python3 -B -m unittest discover -s infra/deploy/tests -v
```

**35/35 passed in 106.332 seconds**, including all 27 prior controls and
8 additional focused tests (the prior provenance control also gained
negative cases). New controls exercise uncertainty inside the actual
switch path, terminal failure before same-admission compensation,
reconciled success without retry, absent/unbound/nonterminal settlement
after a verified hook return, a systemd timeout, a local journal failure,
reconciled migration receipt binding, and adjacent-only invalid
histogram deltas through the actual watch. The tests exercise contract
doubles and disposable loopback/fake-systemd processes; they do not
provide independently durable or native evidence.

Local receipts (not reused as live qualification):

| Receipt | SHA-256 |
| --- | --- |
| `/tmp/bind-pr61-r3-final.AEEPpw/source.txt` | `f4897df222118ed2efef3b2c8809c7036afe30b36b305dc8cf42eccd53938893` |
| `/tmp/bind-pr61-r3-final.AEEPpw/scoped.log` | `43dff155e5d6821f032d206e356786fc25d5c99240b6a57923250bb006e9222d` |
| `/tmp/bind-pr61-r3-final.AEEPpw/ownership.log` | `1387656ff72e58cac650a23117bc23981d96e1f0230ecfcaba5c3ae315d498ad` |
| `/tmp/bind-pr61-r3-final.AEEPpw/ast.log` | `92392aa8d8765d5a4a9feb84752a2f9839342fea532a82d46cd036ea6e828ca5` |

Track ownership passed against the exact staged D19 parent with
`--labels shared` (the inherited CI workflow is a protected evaluation
path); `git diff --check` and AST parsing of all 17 deployment sources/
entrypoints passed. The supplied R2 raw log
`/tmp/bind-pr61-r2-final.yUlmQQ/scoped.log` remains unchanged at
`ea8f2374bffa337886957750bc5725ee3ace6021205d834226575ff93f43451c`.
No duplicate compiler build, containers, real hosts, credentials, live
systemd/sysctl changes, external service requests, tags, pushes, PR
mutations or merges were performed.

Still required: actual independently authenticated deployment authority
adapter and cluster/node-incarnation registry; durable, linearizable
operation and per-effect settlement ledger with independent terminal
reconciliation (including late systemd/edge/migration effects, loss of
authority and same-admission compensation); actual committed migration
receipt producer; independently authenticated authorized tag CI / main
image and native runtime/TLS/credential/drain/lease/Jobs/workload
evidence. Fresh independent Sol review of this restart and required
current hosted/combined-parent qualification remain outstanding;
D19 #67 must land/qualify in order. The named broken-build automatic
rollback gate on authorized staging, including the real five-minute
watch, remains **NOT RUN**. T0.4.5 stays unchecked.
