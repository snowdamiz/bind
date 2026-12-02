# T0.1.8 — hourly automation qualification

Status: local automation harness passes; live acceptance blocked.

## Input identity (2026-12-02)

- Bind main: `aab712f180573ddeb6b3069c210e7307252b2c0d` (#38 landed).
- Incoming automation PR #39: `b1523eb846763cb26afad9e2146d39d5cf7b6e20`.
- Dependency PR #47: `a93060981cc999308cb92f625bf4239c80c0b4e5`; open, not on main.
- Local integration of the above: `7c0e2ce99717dba567229f73344e281b3c02a384`.
- Recorded Mesh gitlink and checked-out source: `f8050490b4c5729505fa6028deaa2dd2607fb789`.
- Observed upstream main: `768c8edf54514d732982a986853ab7a8d55eeb86`.

The automation changes do not change Mesh or the parser. The upstream commit
requires a separate D19 gitlink-only candidate, coordinated independently.

## Offline tests

- `python3 -B scripts/ci/test-mesh-pin-bump.py`: 11 passed.
  The actual prepare/integrate/failure shell blocks run with disposable Git
  remotes and a local fake forge CLI. Cases include exact candidate creation,
  reuse of a manually opened candidate, stale source and base, branch
  protection refusal, multiple-candidate rejection, and failure issue content.
  No real forge writes, production main push, or schedule dispatch.
- `node --test scripts/check-track-ownership.test.mjs`: 33 passed.
- `actionlint` v1.7.11 including shellcheck for the three modified workflows:
  passed. `git diff --check`: passed.

## Recorded-pin regression run

Copied the retained Linux x86_64 source-built Mesh toolchain archive contents
for the recorded pin, verified all six SHA256SUMS entries, and ran its
`meshc --version` in a disposable Ubuntu 24.04 amd64 container on Apple
Silicon: `meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`.
Used a pristine archive of the integration commit, with the packaged runtime
archives, and ran:

```sh
python3 scripts/ci/test-mesh --meshc /toolchain/bin/meshc
```

The health and matcher suites passed. The compiled parser suite
`lib/parser/tests/section5.test.mpl` terminated with SIGSEGV (T0101) after
printing a passing historical seed bind-t216-v3 case 88. The runner returned
a nonzero failure; later suites and consumer are not qualified by this run.
This is an observation in local emulated Linux, not a diagnosis of the
parser or proof of hosted failure. The dependency owner should investigate;
no parser changes are part of this automation task.

Local raw receipt: `/tmp/bind39-qual.8VNDAc/mesh-tests.log`.

## Remaining gates

- Land and independently qualify #47 on current main before retargeting #39.
  Review the resulting actual automation delta and run required hosted checks.
- Founder activation of Actions PR creation remains disabled; no Actions
  setting or branch policy was changed.
- Real scheduled success and failure acceptance remains outstanding. Do not
  weaken gates or intentionally break main to demonstrate the failure case.

## Continuation — full current-suite orchestration (2026-12-02)

This is a separate offline qualification of #39, preserving local repair
`8b79a3ed6c96b8ae5e37ecbebf684b452dfe0efa` and the unchanged
remote #39 head `b1523eb846763cb26afad9e2146d39d5cf7b6e20`.

- Main at start: `57a29987b7f7c0fbeffe8a441c89d424316bdf81` (#66 merged).
- Final incorporated main: `89984e81f531c04682937ee617b3d5805f123e87`
  (#63 session lifecycle landed during work).
- Integrated dependency #47 head: `03ac762f99fababb5d746baf40a12757e6b0370a`;
  still open, not in main.
- Local integration commit before the automation edits:
  `fa87dad0158ac246d604cd8aee1ce350d7e7ff6e`.
- Recorded and checked-out Mesh source: `284e8485a86bb2f172521bd54f7b6b5b37135090`.
  Next upstream Mesh main at observation:
  `26acb0a048f590ed79d419cdee3caa04f71e621c` (separate D19 candidate).
- #13 loader did not land during this work and is not counted as a qualified
  workflow. An unclassified future loader workflow will refuse preparation.

### Historical full-suite evidence used to classify the installed gates

[#66](https://github.com/snowdamiz/bind/pull/66) passed 21 automatic PR
checks and nine exact-head dispatches on head
`93813d2971d17c96dc51208025e2926df0586c4a`, base
`7afa32d286d41b74163bf958d8f0d82883bd74e3`, synthetic merge
`039e11547f8d7f257e1ccb3789dcbbf8c3b71188` with identical candidate tree
`a00d2e84a7516a6b72aa31f6b6295ed0d18dcfde`. Its full Jobs soak recorded
100,000 completed jobs/counters/effects/receipts with zero violations,
incomplete jobs or residual leases. Image publication was skipped as
intended. The nine dispatch runs were:

| Gate | Run |
| --- | --- |
| Database migrations | [46828657427](https://github.com/snowdamiz/bind/actions/runs/46828657427) |
| Index schema | [46828661345](https://github.com/snowdamiz/bind/actions/runs/46828661345) |
| Registry migrations | [46828665322](https://github.com/snowdamiz/bind/actions/runs/46828665322) |
| Tenant identity | [46828668876](https://github.com/snowdamiz/bind/actions/runs/46828668876) |
| Staging OpenTofu | [46828672447](https://github.com/snowdamiz/bind/actions/runs/46828672447) |
| Web | [46828675755](https://github.com/snowdamiz/bind/actions/runs/46828675755) |
| Credentials | [46828679323](https://github.com/snowdamiz/bind/actions/runs/46828679323) |
| Storage | [46828682571](https://github.com/snowdamiz/bind/actions/runs/46828682571) |
| Backup | [46828686090](https://github.com/snowdamiz/bind/actions/runs/46828686090) |

Historical job API receipts confirmed the nested reusable job name shape
(e.g. `trusted / toolchain`, `candidate / toolchain`,
`smoke-services / toolchain`) and the exact run/attempt/head fields.
These are historical evidence, not qualification of the modified automation.

The landed [#63](https://github.com/snowdamiz/bind/pull/63) final candidate
`a687e86edde52ac434802233f1edad9cae3d426b` on #66 main passed native tests
9/9, six active laws, five fixture checks, and its hosted disposable
PostgreSQL 18.7/session lifecycle gate. Its
[hosted native receipt](https://github.com/snowdamiz/bind/actions/runs/46832707358/artifacts/15581822256)
archive SHA-256 was
`5492f0cf32356cda6feef51dd69a86afea6857258b73e73b9e901ce2663b6329`.
The actual installed session qualification is now a mandatory exact-head
reusable lane in #39, not an inferred additional pass on the next pin.

### Offline evidence

The checked-out source pin matches the declared gitlink. No compiler build or
heavy database suite was repeated on the constrained host. This is an
orchestration qualification, not a claim that the future pin has passed.

- `python3 -B scripts/ci/test-mesh-pin-bump.py`: 16 passed; retains the prior
  11 tests and adds exact same-run receipt, nested skip, stale attempt, ruleset,
  unclassified workflow and candidate-arrival controls using disposable
  Git repositories and a mocked forge CLI.
- `python3 -B scripts/ci/test-mesh-bump-coverage.py`: 14 passed, including
  unknown workflow/job, incorrect head/trusted base, missing integration
  dependency, image drift, permissions, failed/skipped callers, nested-job
  omission, stale run, foreign job, duplicate/truncated receipts.
- `python3 -B scripts/ci/mesh-bump-coverage.py inventory`: 23 required
  caller dependencies including prepare; 35 required actual job identities
  including test and prepare; 22 qualification lanes. Covers all 30
  historical #66 qualification jobs, plus both parser differential and
  session jobs, sharing the equivalent compiler/image-producer invocation.
  The main-only image publication job is explicitly excluded.
- Ownership tests: 33 passed. Actionlint v1.7.11 with shellcheck for the
  modified workflows passed.

No hosted workflow was dispatched, no main or PR ref was pushed or merged
on the forge, no Actions setting or branch policy was changed, and no new
candidate or PR was created. The dependency #47 must land first. Fresh
independent protected-path review, exact current-base qualification, hosted
automation and founder-only acceptance remain required.

## Loader campaign extension after #13 landed (2026-12-02)

Preserved local repair `db2031e02ce77305d57a2dcaf9ad76a692b26f28`.
Integrated actual Bind main `7d7e55038836276e64ab85fbd917cfccf332609b`
in local merge `584a2871e72ce8affb8dc24cf289f721e32fc816`.
The recorded and checked-out Mesh pin remains
`284e8485a86bb2f172521bd54f7b6b5b37135090`.

Historical landed [#13](https://github.com/snowdamiz/bind/pull/13) exact-model
qualification: reviewed head `3a816caf2b8b4dea82f52dd775ccaf7862eeaaf7`,
base `89984e81f531c04682937ee617b3d5805f123e87`, synthetic merge
`905e7f50fc7120475541183a9fb7c40446a05ac7`, candidate tree
`add15675e500f5389a1ad766f765f315e585f6cc`. All 12 applicable checks passed,
including 54 active laws and 32 preserved requirements. The
[full campaign receipt](https://github.com/snowdamiz/bind/actions/runs/46836433649/artifacts/15583505208)
recorded 1,000,000 distinct schedules, 60,293,337 checkpoints, 83 named
cases, 86 negative controls, 148 coverage keys and all 16 profiles. The
independently reproduced summary SHA-256 was
`d8d5bc15917403b5cb97a6339a45c37f58befa9a5c033d83a47011c7162c0256`.
This is the landed executable model evidence, not a qualification of a new
Mesh pin or the modified hourly workflow.

Historical job API response for run `46836433649`, attempt 1, confirmed
six distinct job names and successful conclusions: `named-and-controls`,
`campaign (0)`, `campaign (250000)`, `campaign (500000)`,
`campaign (750000)`, and `aggregate`. The hourly reusable workflow now
binds `checkout_ref` and `mesh_revision` from preparation, verifies HEAD
and the declared Mesh gitlink in each job, and preserves the landed
campaign/aggregate commands, seed intervals, artifacts and gates unchanged.
The same-attempt receipt requires all six nested names prefixed `loader / `.

Before the later ordered merges, the pre-extension inventory was regenerated
from exact `db2031e0` in a disposable directory and compared to the
loader-only inventory: all 23 prior caller dependencies and all 35 prior
job identities remained; the only additions were the loader caller and its
six job identities (23 qualification lanes, 24 callers including preparation,
41 required job identities).

Lightweight local checks:

- `scripts/ci/test-mesh-pin-bump.py`: 18 tests passed; preserves the prior
  16 tests and adds
  real disposable-Git candidate/pin identity checks and rejection of a
  missing loader shard despite green caller and aggregate.
- `scripts/ci/test-mesh-bump-coverage.py`: 23 tests passed after the ordered
  merges, including exact six
  loader job identities, matrix seed/size/fail-fast drift, unknown matrices,
  revision-binding and control/aggregate drift, every missing/skipped leaf
  and stale-attempt rejection.
- Landed `evals/loader-protocol/test_aggregate_receipts.py`: 10/10 synthetic
  metadata controls; no new campaign execution.
- Actionlint with shellcheck, ownership self-tests (33/33), and diff checks
  passed locally.

No new model campaign, compiler build, live service, workflow dispatch, PR,
remote push or merge was performed. #47 remains a required dependency before
publication/retargeting, and the next D19 candidate remains coordinator-owned.


### #25 and #62 ordered layers landed during this work

Actual main advanced to `e5b84177de71ec156fe1fa6f8a6477daf1400055`
(#25), then `78ce31802bad97280b537a3c0ca20b655a88e86a` (#62).
Both were integrated locally in `d3a5799c08350978f14477cc7075a5ab13737284`
with the same recorded Mesh SHA.

Landed [#25](https://github.com/snowdamiz/bind/pull/25), head
`72fb3faebd75c0cf1e6ec28c0e3b5bec3ecaa835`, adds the installed
`staging-config-qualification.yml` workflow. Its
[bounded hosted configuration gate](https://github.com/snowdamiz/bind/actions/runs/46836525046/job/143306224976)
passed 54 placed-template assertions and disposable PG16.16 bootstrap
controls; all seven applicable checks passed. The hourly workflow calls
the same synthetic configuration, render/lint and disposable database
gate with the exact candidate checkout. No staging hosts or live deployment
are invoked.

Landed [#62](https://github.com/snowdamiz/bind/pull/62), head
`b436aa58faea6304e463d072d2c19677d60278dd`, adds no workflow. Its
[gate report](https://github.com/snowdamiz/bind/blob/b436aa58faea6304e463d072d2c19677d60278dd/docs/gates/service-paths.md)
records 10/10 native tests, 54 active laws verified and preserved, 22
target-specific unsupported pending diagnostics, and all applicable current
hosted checks passing. Locally executed the actual law-package discovery
and the actual regression-discovery script with compiler invocation mocked:
`bind-service-paths` and both `decisions.test.mpl` and
`service_paths.test.mpl` are included by the existing law/toolchain gates.
No new service-path compilation or test execution is claimed.

Final inventory: **24 qualification lanes, 25 required caller dependencies
including preparation, and 42 required actual job identities including
preparation and self-tests**. Relative to exact `db2031e0`, the only new
caller IDs are `loader` and `staging-config`; the only new job IDs are
the six loader jobs and `staging-config / config`. Every previous identity
is preserved. Unknown future workflow/job/matrix definitions still fail
closed before preparation.

## Synthetic deployment-controller extension after #67 and #61 landed

Preserved local repair `9262c46ca1da4bef9bb542b9e4048cc00c2008d1`.
Integrated actual main `dddb5cfd97e50f1bdffb2db67dd798db741ace7b`
(#61) in local merge `6f5d29428040b03f2a73ca06615d334d8812c593`,
including landed #67 and the exact recorded and checked-out Mesh pin
`26acb0a048f590ed79d419cdee3caa04f71e621c`.

Historical [#67](https://github.com/snowdamiz/bind/pull/67) qualified its
exact gitlink-only candidate `0f908f712fede5210f9e9a60aacfa4cdd0a63156`
on base `78ce31802bad97280b537a3c0ca20b655a88e86a`, synthetic merge
`6d120d46f2813d14ab6a15430c9802334b2ebd3f` with the identical candidate
tree. All 23 applicable PR jobs and eleven separately dispatched installed
path-filtered workflows passed, including the
[full loader campaign](https://github.com/snowdamiz/bind/actions/runs/46838997154/artifacts/15584102950)
with 1,000,000 schedules and 60,293,337 checkpoints and the
[staging-config gate](https://github.com/snowdamiz/bind/actions/runs/46839001578).
The [Jobs soak](https://github.com/snowdamiz/bind/actions/runs/46838905209/artifacts/15584287955)
reported 100,000 completed jobs and zero incomplete jobs, leases or
invariant violations. The source-built
[compiler artifact](https://github.com/snowdamiz/bind/actions/runs/46838905209/artifacts/15583888519)
had verified archive SHA-256
`7400ca44dbb69f1a43818fc92adb8b60a43a135a948f483be5f8dc435bc9d973`.
These are preserved historical landed-pin receipts, not a qualification of
the modified hourly workflow or its next candidate.

Landed [#61](https://github.com/snowdamiz/bind/pull/61), head
`baf9ef8d799e710f0d0ef0b4f60594df84fa8a84`, installs
`deploy-qualification.yml`. The
[exact synthetic gate](https://github.com/snowdamiz/bind/actions/runs/46843090389)
tested synthetic merge `673301a90fe294e33fc1d662125a9fe77dabd367`
and passed 35/35 disposable controller tests. The
[receipt archive](https://github.com/snowdamiz/bind/actions/runs/46843090389/artifacts/15586075831)
SHA-256 was
`838099d0c38b463de313558380fc767bb72f5ca25246c6d00fc7346c97f3242b`.
This is not actual staging rollback acceptance.

The hourly workflow calls this installed bounded read-only job using
`checkout_ref` bound to the exact candidate head. The original synthetic
unittest, timeout, checkout credentials policy and artifact receipt are
unchanged. The coverage validator refuses any other step, command,
environment, credential/secret input or non-read-only qualification job
shape, and requires `deploy / synthetic-rollback` to complete in the exact
same run and attempt. No live deployment, host, credential or release path
is called.

Final inventory: **25 qualification lanes, 26 required caller dependencies
including preparation, and 43 required actual job identities including
preparation and self-tests**. Relative to `9262c46`, the only added caller
and job identities are `deploy` and `deploy / synthetic-rollback`.
All previous 42 identities and fail-closed controls are preserved.

Lightweight qualification only:

- Disposable orchestration harness: 19 passed (prior 18 plus a skipped
  synthetic-deploy job under an otherwise green caller).
- Coverage/receipt checks: 26 passed (prior 23 plus exact checkout, synthetic
  boundary, and missing/skipped deploy receipt controls).
- Ownership self-tests: 33/33 passed. Actionlint with shellcheck and diff
  checks passed locally.

No new synthetic deployment gate execution, compiler/service build,
live service, dispatch, new bump, PR, remote push or merge was performed.
#47 still blocks publication and retargeting of #39; its M17 and SQL R1
holds remain outside this automation task.

## Bounded objectstore and exact PR-base extension after #68, #4 and #23

Preserved local repair `99716729db28d7419e65b640869f74f085c51d84`.
Integrated actual main `a6cb60caeba8a5603b0090b4e31f6142b1166123`
in local merge `3909929042cfdd67b081b76ae282d8e8085a497c`.
The Git tree records exact landed Mesh `749fab8e1137305258015af2b7b7a27632bf06e3`.
Per disk restriction, the physical submodule remains untouched at
`26acb0a048f590ed79d419cdee3caa04f71e621c`; all local orchestration
tests use Git objects and disposable fixtures, not a source-built compiler.

Historical landed [#4](https://github.com/snowdamiz/bind/pull/4) at
`8ef4fa3e9dbc7dbac9b08a83fb099fb61a9bb0a1` reported 8/8 compiled
template tests, 8/8 Node regressions, both snapshot matches, two native
scalar proofs/replays and 54 preserved active requirements (56 verified).
All 11 applicable hosted checks passed on synthetic merge
`d7f0fda78904214fe156b435129f632089204f08`; see
[its gate receipt](https://github.com/snowdamiz/bind/blob/8ef4fa3e9dbc7dbac9b08a83fb099fb61a9bb0a1/docs/gates/auth-email-templates.md).
No standalone workflow was added. Actual law package discovery includes
`bind-templates`; the compiled regression is discovered by the existing
toolchain gate. The historical Node receipt is not a new qualification.

Historical landed [#68](https://github.com/snowdamiz/bind/pull/68) qualified
gitlink-only head `c82a79e9dfe72861ca04f2e261ecc6eb6068fd53`, base
`d63901bc0070328081c74c26b94e9e576bcfbfb1`, synthetic merge
`615f820ad717eff0cc0be3e40c8b61375db653e0`, with identical candidate
tree. All 23 applicable PR jobs and twelve exact-head path-filtered
dispatches passed, including synthetic deploy. The
[Jobs soak](https://github.com/snowdamiz/bind/actions/runs/46867682968/artifacts/15599970558)
archive SHA-256 was
`26e72f51e029ded0c974d92805af1a901b305c4eea0122d1070089e618b1ed62`;
100,000 completed jobs, zero incomplete jobs, leases or violations. The
[loader campaign](https://github.com/snowdamiz/bind/actions/runs/46867762019/artifacts/15598960431)
independently reaggregated to
`65ca06a751e32de60964e0f80c7b961c655ba0c6f4224b03bd35560a1f763bfb`
(1,000,000 schedules, 60,293,337 checkpoints). The
[compiler artifact](https://github.com/snowdamiz/bind/actions/runs/46867684006/artifacts/15597943737)
archive SHA-256 was
`f584a08dd2aebcdd7f180757d2668fc7fabdf1ac29a30de4ef80eac9d6680a39`.
These receipts qualify the landed pin, not the unpublished automation.

Historical landed [#23](https://github.com/snowdamiz/bind/pull/23) R4
`d2d8c70963389fe2e9e7f329b39ad9285f32c13a` has the same actual Git tree
as merged main (`fbc148759280b330f0649c54706b028938ea4f77`).
All 11 applicable hosted checks passed; active 63 verified, 56 preserved,
51 genuine pending (not proofs). The
[bounded MinIO job](https://github.com/snowdamiz/bind/actions/runs/46880540263/job/143458560798)
[receipt](https://github.com/snowdamiz/bind/actions/runs/46880540263/artifacts/15602703915)
archive SHA-256 was
`bfa2f334534b0133412f49f68b2ee7fa46b3cfae4666acae6f8fa5c63058b894`.
18 Python, 21 native objectstore and three native gate tests passed; eight
8 MB objects: eight PUT, eight LIST, eight GET, zero errors against
disposable loopback MinIO. Full live T0.3.4/12 remains pending. Actual
historical job API confirmed `toolchain / toolchain` and `local-minio`.

The hourly workflow now invokes the same read-only reusable objectstore
workflow at exact candidate HEAD, with an independent `-objectstore`
source compiler artifact, unchanged checksum and Git revision checks,
and unchanged bounded `--hosted-smoke` commands. The validator rejects
changed scope, compiler identity/suffix, environment or secret inputs,
and requires both nested actual job identities. There is no live R2,
external credential, secret, or deployed-host invocation.

### PR API base metadata is not a Git ref

Observed read-only on #39 in this turn: both `gh pr view --json baseRefOid`
and REST `base.sha` reported stale
`a93060981cc999308cb92f625bf4239c80c0b4e5`; Git advertised its
`bind/parser-differential` base branch at
`03ac762f99fababb5d746baf40a12757e6b0370a`. The remote PR was not mutated.
This demonstrates why branch names and a tested commit graph alone are
insufficient for delivery authorization.

At preparation, receipt issuance and immediately before delivery, the
workflow now requires exact PR number/state/base branch/base SHA/head SHA
from the PR API and an exact two-ref Git advertisement (main and PR head).
Any mismatch, missing metadata or late ref drift fails closed, without
opening a second candidate or integrating. The existing single direct
child, gitlink-only validation, trusted baseline, protection checks and
non-force push remain unchanged.

Final inventory: 26 qualification lanes, 27 caller dependencies including
prepare, 45 required job identities including test and prepare. Relative
to `99716729`, the only added caller is `objectstore` and the only added
job IDs are `objectstore / toolchain / toolchain` and
`objectstore / local-minio`. All 43 prior identities remain.

No heavy build, container, source cleanup, physical submodule update,
real fixture run, live service, dispatch, push, PR or settings change.
#22 remains unlanded; #47 still requires its actual final public core/parity
gate. Local #39 preserves the old parser stack ancestry and remains
unpublished pending actual #47.

Lightweight qualification: 24/24 disposable orchestration tests, 30/30
coverage/receipt tests, 33/33 ownership self-tests, cached Actionlint
v1.7.11 with shellcheck (rerun from the existing local module with network
lookup disabled), and diff checks passed. The late-main and late-PR-head
controls exercise disposable Git refs; they do not touch the real
repository's remote refs.

## Prospective matcher-throughput lane — staged only, not landed

The independent local follow-up branch `t3/mesh-bump-39-matcher-staged`
starts from the preserved automation repair
`89f7aab8b38aa4c0a36ac979a52368107fb7c6bb`. The original local
`t3/mesh-bump-39-qualification` branch remains at that repair. No
prospective #22, #69 or #47 parent tree has been merged; the incorporated
actual Bind main remains `a6cb60caeba8a5603b0090b4e31f6142b1166123` and
recorded Mesh gitlink remains `749fab8e1137305258015af2b7b7a27632bf06e3`.
The physical submodule remains untouched.

### Exact prospective source and historical evidence

The workflow is sourced from the actual Git object
`9c1e61733c7a273b2d18caff6140981fd6912140:.github/workflows/matcher-throughput.yml`,
blob `a9072d64b4d21c453710daa16238936f9ae51257`. The staged #22 tree
records Mesh `ebd49fece6a0d000604eb2c4c7e4b1b20c587469`, but this
automation-only follow-up neither takes that pin nor adds the #22 sources.
The same original workflow blob is present in published #22 predecessor
`cf7b6797d625f6f1f06f4518b510bae47c23970c`.

Historical [native throughput run 46882109104](https://github.com/snowdamiz/bind/actions/runs/46882109104)
on the published predecessor had all three exact job names successful:
`toolchain / toolchain`, `throughput (simple)`, and
`throughput (production)`. Both native implementation jobs ran successfully
on the earlier landed Mesh pin, not on the prospective #22 candidate.
The [production receipt](https://github.com/snowdamiz/bind/actions/runs/46882109104/artifacts/15603466753)
archive SHA-256 was
`19dd3c073198050644e526aea7810cb26e8e931e04ee7973b6c7fb2f73b8f08b`;
five one-million-row rounds, 990,000 expected matches, intentional
misses and zero errors per round, median 70,367.152 lines/core/s.
The simple implementation is baseline-only. This is historical
matcher-path qualification; neither throughput on the next pin nor
assembled loading or the remaining pending-law contract is qualified here.

The original prospective runner blob is
`89ba37187233de0db16a888b86d1faaf6ec8b181` at
`evals/gates/loader/run.py`, with `LINES = 1_000_000`, `ROUNDS = 5`,
`TARGET = 50_000`. The adapted workflow blob is
`ed9d5af08569387865d8a94c4105e3569d28a6c5`.
An exact source diff shows only the workflow_call checkout_ref input, the
nested toolchain's checkout_ref, and the candidate checkout ref additions.
Every shell command is byte-identical to the prospective source. The
artifact suffix, SHA256SUMS and pin checks, native optimized build,
focused regressions, smoke and five full rounds, matrix, timeout and
separate implementation receipt upload remain unchanged.

### #69 is in flight, not PASS

At the read-only observation, [#69](https://github.com/snowdamiz/bind/pull/69)
was open at candidate `08f2ab85ebfa0f5751a10885151e4513c97da0f9`,
based on actual main `a6cb60caeba8a5603b0090b4e31f6142b1166123`, with
gitlink `ebd49fece6a0d000604eb2c4c7e4b1b20c587469`. The actual PR body
recorded these exact-candidate supplemental dispatches **not yet passed**:

| Workflow | Dispatched run |
| --- | --- |
| database-migrations | [46892215269](https://github.com/snowdamiz/bind/actions/runs/46892215269) |
| index-schema | [46892224090](https://github.com/snowdamiz/bind/actions/runs/46892224090) |
| registry-migrations | [46892229759](https://github.com/snowdamiz/bind/actions/runs/46892229759) |
| tenant-identity | [46892235897](https://github.com/snowdamiz/bind/actions/runs/46892235897) |
| staging-tofu | [46892240764](https://github.com/snowdamiz/bind/actions/runs/46892240764) |
| web | [46892245434](https://github.com/snowdamiz/bind/actions/runs/46892245434) |
| credential | [46892252284](https://github.com/snowdamiz/bind/actions/runs/46892252284) |
| storage-spike | [46892260383](https://github.com/snowdamiz/bind/actions/runs/46892260383) |
| backup | [46892266696](https://github.com/snowdamiz/bind/actions/runs/46892266696) |
| loader-protocol | [46892271501](https://github.com/snowdamiz/bind/actions/runs/46892271501) |
| staging-config | [46892276766](https://github.com/snowdamiz/bind/actions/runs/46892276766) |
| deploy | [46892282050](https://github.com/snowdamiz/bind/actions/runs/46892282050) |

No status polling, dispatch or qualification result was inferred.
Matcher was not an installed #69 gate at this observation.

### Prospective inventory and offline controls

Comparison against the exact preserved `89f7aab8` inventory proves every
prior 45 job identity and 27 caller dependency remains. The sole new
caller is `matcher`; the only three added job identities are
`matcher / toolchain / toolchain`, `matcher / throughput (simple)` and
`matcher / throughput (production)`. Prospective totals: 27 qualification
lanes, 28 caller dependencies (including preparation), 48 job identities
(including test and prepare). The actual preserved pre-#22 branch remains
26 lanes/45 job identities.

The coverage checker admits only the exact two-member matcher matrix,
rejects altered or missing artifact identity, build optimization, smoke
and five-round command, job environment/secret inputs and unclassified
matrix changes. Every required leaf must independently succeed in the
same exact run/attempt; a green parent caller does not excuse an omitted,
skipped or stale native job.

Lightweight source-only checks: 25/25 disposable orchestration tests,
35/35 coverage/receipt tests, 33/33 ownership self-tests. Parsed YAML
inventory and all 14 hourly/matcher Bash run blocks. The sole pre-existing
matcher ShellCheck SC2129 style warning is the unchanged consecutive
environment-file redirects; no command was changed merely to suppress it.
No actionlint installation or build was attempted.

This is intentionally a prospective source-only patch, not publication
or acceptance. Fresh independent protected-path review and exact actual
parent reconciliation after #47 and #22 have landed are still required.
Compare the landed matcher workflow and runner blobs and adapt only any
actual reviewed change; do not assume the prospective blob or current
parser workflow is final. No new worktree, remote changes, source/build
execution, submodule update, or hosted dispatch.

## Prospective #47 R7 split-conformance receipt coverage — staged only

The separate local branch `t3/mesh-bump-39-conformance-staged` starts at
`4147e63cdf1945b28f0f71fe2d6c1d471e4473cc`. The prior matcher-staged
branch and original `89f7aab8` automation repair remain unchanged. No
prospective parent tree or parent-owned workflow, wrapper, public pin,
parser source, law or expected output is merged or edited by this delta.

Actual main observed `8194b459e1d006babcfe783425bb66a00edb1fca` includes
landed #69 (`f85360b`, all 25 PR jobs plus 12 supplemental gates) and #22.
Its actual Git tree `69d8dbd4242a038f5a20fb4a3b01cf7569855aa7` matches
prospective #22 `9c1e61733c7a273b2d18caff6140981fd6912140` exactly; the
reported final native production median is 70,685.820 lines/core/s.
The actual landed pin is `ebd49fece6a0d000604eb2c4c7e4b1b20c587469`.
These are historical landed receipts, not a qualification of #39.
This independent stage intentionally leaves the earlier incorporated main
and recorded/physical gitlinks unchanged until final #47/#22 reconciliation.

### R7 exact source contract

Source: `52cb27e41c57f470080d54d1de11ce514f1ffbae`, child of R6
`bdf318449eea03aa543cd7d5338da01ebb48b17a`.

| Reviewed prospective source | Git blob |
| --- | --- |
| `.github/workflows/mesh-laws.yml` | `46955ca2861414df14280ab6b861f3bc970c4a75` |
| `.github/workflows/parser-differential.yml` | `53aada41805f99434b17426dad94098ed74ccd34` |
| `evals/parser-diff/public-pin.json` | `a8a1a6c7db2d303443edb9647a3c66ec9df09e56` |
| `evals/parser-diff/public_checkout.py` | `c6c328b12409f64eaa242bcbd41e7ee3ec3fa57c` |
| `scripts/ci/qualify-parser-conformance` | `d573d5a5fbb53c551642367c66939d6800bdc67c` |
| `scripts/ci/test-parser-conformance-jobs.py` | `cd5060c59b26f3cee94647d7f8f4d73d9438a651` |

The exact reviewed public pin in that source is
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`, publication-ready, with
bound vector/core/runtime tree and core blob identities. No pin
substitution or alternate public source was made. R7 already exposes
`workflow_call.checkout_ref` and `baseline_ref`; the existing #39
caller binds both from the exact candidate/base. **No additional
workflow adaptation or parent-owned source change is necessary.**

R6 reported the full 3,600-second strict differential (6,200 cases, no
disagreement), all 933 normal Mesh vectors and all 1,425 SQL evaluations
including 522 private fixtures. Its combined conformance job was canceled
during the GC phase at the original 40-minute bound. R7 retains the
normal and complete GC commands in independent 40-minute jobs and retains
the original required `conformance` identity as a fail-closed join.
The exact R7 source and public pin are prospective; protected review and
complete hosted GC/conformance remain pending. No R7 hosted PASS is inferred.

The #39 coverage code now accepts the dynamic public-ref expression only
for the exact three R7 public checkout sites, with the exact reviewed
selector immediately preceding the public checkout and the exact candidate
checkout preceding that. It verifies the reviewed R7 pin/helper/wrapper/
contract-test bytes and rejects a missing or changed source for
reconciliation. Both bounded child job definitions, candidate and trusted
compiler bindings, and the aggregate join are checked against the exact
R7 contract. No integration, preparation, protection, law-acceptance,
public-pin selection or parser acceptance code is changed.

### Disposable exact-source fixture and results

The staged branch intentionally does not contain the unlanded R7 workflow
or support files. Its ordinary inventory refuses qualification, reporting
both missing conformance jobs until actual parent reconciliation.

For offline proof only, a new **disposable Git fixture**, not a linked
worktree, was created at `/tmp/bind39-r7-qualification.LjTGNK`.
It contains the previously staged workflow inventory with only the
six exact Git blobs above overlaid, plus the independent coverage and
orchestration scripts/tests; its disposable Git link records the R7 pin.
No actual parent trees were merged, no public checkout fetched, and no
compiler, parser, SQL service or container was run.

The fixture regeneration procedure is:

```sh
r7=52cb27e41c57f470080d54d1de11ce514f1ffbae
fixture=$(mktemp -d /tmp/bind39-r7-qualification.XXXXXX)
mkdir -p "$fixture/.github" "$fixture/scripts/ci"
cp -R .github/workflows "$fixture/.github/workflows"
for f in .github/workflows/mesh-laws.yml .github/workflows/parser-differential.yml \
  evals/parser-diff/public-pin.json evals/parser-diff/public_checkout.py \
  scripts/ci/qualify-parser-conformance scripts/ci/test-parser-conformance-jobs.py
do
  mkdir -p "$fixture/$(dirname "$f")"
  git show "$r7:$f" > "$fixture/$f"
done
cp scripts/ci/{mesh-bump-coverage,mesh-pin-bump,test-mesh-bump-coverage,test-mesh-pin-bump}.py "$fixture/scripts/ci/"
git -C "$fixture" init --quiet --initial-branch=main
git -C "$fixture" add .github scripts evals
git -C "$fixture" update-index --add --cacheinfo 160000,ebd49fece6a0d000604eb2c4c7e4b1b20c587469,vendor/mesh
git -C "$fixture" -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m 'Disposable R7 source overlay'
(cd "$fixture" && python3 -B scripts/ci/mesh-bump-coverage.py inventory &&
 python3 -B scripts/ci/test-mesh-bump-coverage.py &&
 python3 -B scripts/ci/test-mesh-pin-bump.py &&
 python3 -B scripts/ci/test-parser-conformance-jobs.py)
```

Exact previous inventory comparison: all 28 caller dependencies and all
48 required job identities remain; the **only additions** are
`qualify / conformance-normal` and `qualify / conformance-gc-stress`.
Prospective totals: 27 qualification lanes, 28 callers including
prepare, 50 required actual job identities including test and prepare.
The original `qualify / conformance` remains mandatory. Missing, failed,
skipped, canceled, stale-attempt child or aggregate receipts fail closed.

- 41/41 coverage/receipt controls PASS against exact R7 fixture.
- 26/26 disposable orchestration controls PASS, including refusal on a
  missing GC-stress child despite green caller and join.
- 5/5 original R7 offline contract/command-boundary tests PASS against the
  exact R7 fixture, using its recording stand-ins, not actual gate execution.
- 33/33 ownership self-tests PASS.
- Exact fixture YAML inventory, all 34 relevant Bash run blocks and R7
  wrapper Bash syntax PASS. No tool/build/install/container was invoked.

Fresh independent protected-path review and actual parent reconciliation
remain mandatory once #47 lands. Retained staged branches are not pushed,
retargeted, or accepted for live schedule execution.

## Actual-parent reconciliation after #47 R7 landed

Actual Bind main at reconciliation:
`2808d0af50f51790d4e0a0f396e3d0a66fbff27a`, tree
`2afa708641fa40d34fd66f8f90e179fd38fabf14`, exactly the independently
reviewed #47 head `52cb27e41c57f470080d54d1de11ce514f1ffbae`.
The recorded gitlink is the actual landed pin
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469`.
The on-disk submodule remains deliberately unchanged at
`26acb0a048f590ed79d419cdee3caa04f71e621c`.

The local source composition commit
`1e4a6cab538197ba67a387a13225fcef8c03f655` has exact parents
`2808d0af50f51790d4e0a0f396e3d0a66fbff27a` (actual main) and
`0afde033c05dfc48ff668fc166a7558be3c0eb60` (preserved staged automation)
and tree `0bc5885874be2d7b17d2c1e3296decc827fee91d`.
The graph also preserves the actual still-published #39 head
`b1523eb846763cb26afad9e2146d39d5cf7b6e20` in ancestry.
All previous local review/staging refs remain unchanged.

Constructed with a disposable Git index from the **actual main tree**
plus exactly 28 explicit automation-owned path overlays from the staged
commit. The [composition manifest](mesh-pin-automation-composition.json)
records every overlay and blob. The only subsequent changes are this
receipt, the final runbook clarification and that manifest. The composed
candidate delta contains no parent-owned parser/matcher/application
source, law, expected result, schema, plan, AGENTS.md, or gitlink changes.
In particular, the actual R7 `mesh-laws.yml`, `parser-differential.yml`,
public pin, helper, wrapper and join tests exactly match landed main.
The actual matcher source workflow blob is the staged provenance blob
`a9072d64b4d21c453710daa16238936f9ae51257`; its only automation edits
remain the seven checkout-related added lines. No prospective parent
was used to select actual parent source.

### Landed R7 receipt, not #39 hosted acceptance

[#47](https://github.com/snowdamiz/bind/pull/47) is merged at exact
reviewed head above, with exact `shared` and
`parser-full-qualification` labels; all 16 applicable checks passed
after independent integration/evidence review.

- [R7 full differential](https://github.com/snowdamiz/bind/actions/runs/46917458827/job/143589967808):
  3,619.409 actual seconds, 6,350/6,350 current-seed comparisons,
  933/933 golden, 500/500 historical, all four seeded controls
  caught/replayed, zero unexpected disagreements or diagnostic differences.
  [Receipt](https://github.com/snowdamiz/bind/actions/runs/46917458827/artifacts/15633486510)
  SHA-256 `5402040efde7d74e92c3c3ba67a0665604ded8381c25b7759403258fe58c12c6`.
- [R7 laws and conformance](https://github.com/snowdamiz/bind/actions/runs/46917459030):
  normal Mesh 933/933; SQL 1,425 evaluated, 30 documented refusals,
  zero failed; GC stress 933/933 plus 49 focused parser tests and compiled
  consumer. Both child leaves and mandatory aggregate passed. 68 active
  requirements preserved and verified; 66 genuine pending obligations,
  not proofs.
- [Current matcher qualification](https://github.com/snowdamiz/bind/actions/runs/46917458807):
  production 70,325.688 lines/core/s and simple baseline 261,294.665.

The actual public pin remains
`72ecfb1734357b3b77696bfd4b8a8f43304a185d` with exact bound trees and
blobs. Prior #69/#22 and earlier receipts above remain retained. The
full-duration PR result is not a nightly observation or a successful
hourly automation run.

### Repository protection and activation observation

Read-only observations on actual main at the above exact base:

- Branch API `protected=false`; protection enabled false, required
  status checks/contexts empty and enforcement off.
- Applicable branch rules endpoint returned `[]`.
- Actions default workflow permissions `read` and
  `can_approve_pull_request_reviews=false`.
- Actual remote #39 remained open at `b1523eb8`, with API base branch
  `bind/parser-differential` and stale `baseRefOid=a9306098...`.
  Git advertises the parser branch at `52cb27e4...`.

The absence of branch protection is not a protected-path review,
qualification receipt, or activation authorization. The coordinator's
standing ordinary in-plan merge authorization does not replace the
fresh independent protected-path review or actual hosted checks for
this changed automation. Existing automation integration guards remain
byte-identical to the staged source: exact same-run qualification,
candidate/PR/base/head identities, one outstanding candidate, strict
protection/rules checks, non-force delivery and failed-candidate issue
reporting. A protected or rule-governed branch refuses direct delivery;
no bypass or requirement relaxation is introduced.

Actual current-branch hosted qualification of #39 and the named T0.1.8
successful automatic bump and actual failing-bump/fix-forward acceptance
are **not run**. Founder-only Actions PR creation activation remains
separate. After independent review, publish/retarget the existing PR only
through the coordinator's ordinary process, rechecking actual base/head
identity and all required current checks. Do not treat local disposable
success and failure controls as hosted schedule acceptance or mutate
settings to make a gate pass.

### Actual composed-tree offline qualification

All tests now ran directly in the actual composed checkout, without the
prior prospective overlay:

- Coverage and receipt controls: 41/41 PASS.
- Disposable orchestration controls: 26/26 PASS (including local success,
  failure-issue, stale base/head/attempt and protected/rules refusal).
- Exact landed R7 offline contract controls: 5/5 PASS (recording stand-ins,
  not compiler/SQL execution).
- Ownership self-tests: 33/33 PASS; the actual main delta touches only
  the evaluation track and neutral documentation.
- Actual inventory: 27 qualification lanes, 28 required caller dependencies
  including preparation, 50 exact required job identities including test
  and prepare. Matcher three identities and both conformance children plus
  aggregate are present; no prior required identity is lost.
- Cached, offline Actionlint syntax/expression checks for every installed
  workflow PASS (shellcheck disabled for that syntax pass; the previous
  original matcher SC2129 style observation remains unchanged). All 38
  relevant hourly/R7/matcher Bash run blocks and the exact R7 wrapper
  parse successfully.

The committed composition manifest retains the full raw required identity
inventory and test-log SHA-256s. Actual parent source, pin and underlying
acceptance commands have no diff from landed main. No real automated
candidate, successful/failing hosted schedule acceptance, live-service
test, installation, remote publication, or settings change was performed.
