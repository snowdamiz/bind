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
