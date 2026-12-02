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
