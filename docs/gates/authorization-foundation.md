# T10.5: typed authorization foundation

Local qualification passed on December 4, 2026. This report covers the pure
[authorization package](../../lib/projects/authorization/README.md), not the
API or session integration required by [section 13](../plan/13-product-surface.md).
T10.5 and T1.5.4 remain open. Independent source review and hosted qualification
are still required.

## Source and toolchain

- Bind parent: `4a6ee51fc36e7fa2cb4db8ef55c28bbd240ea899`.
- Original held source tree: `d4b4229934a89aed6d91daaacbd21b5cad0acbda`.
- Reconstructed source tree before this report: `c4d3f6cc782286fa8d269a71f71e9d235976995a`.
- Original and reconstructed binary patch SHA256:
  `d885709c85ee6854b6d50aa037f0913ffb2458fc91dd96a27a283661841ea02b`.
- Mesh pin: `49be1d663c551694c16b42810f01e07805ee9c65`.
  The previous attempt built `meshc 0.1.13` from that pin. The recovery used
  the same retained compiler and runtime archives after checksum validation.
  No rebuild or source change was needed.

## Gate results

The first attempt (Guardee4aecba) qualified the unchanged source with the
exact-pin compiler. The recovery (Guardbd0bb031) authenticated its retained
evidence and ran the three remaining commands.

| Check | Actual result | Attempt |
| --- | --- | --- |
| `meshc test lib/projects/authorization/tests/authorization.test.mpl` | Exit 0; 14 compiled tests, 57 named actions across 20 typed contexts (1,140 decisions) | First |
| Active typed law | Exit 0; native verification and independent verdict, original requirement preserved | First |
| Project-bound independent proof replay | Exit 0; verified, matched, preserved | First |
| Candidate-wide normal law gate | Exit 0; 97 verified across 17 packages, all 96 existing requirements preserved | First |
| `python3 -B scripts/ci/test-mesh-laws.py` | **Exit 1; 19 tests, 2 failures and 11 errors** | First |
| Same D20 self-test command, canonical `TMPDIR` | Exit 0; 19 tests passed | Recovery |
| `python3 -B scripts/ci/test-pending-laws.py` | Exit 0; 24 tests passed | Recovery |
| `python3 -B scripts/ci/check-pending-laws.py --root <exact candidate> --meshc <retained compiler>` | Exit 0; 35 executable files and 67 target-specific V0003 unsupported verdicts | Recovery |

The first D20 self-test failure is preserved, not counted as a pass. Its
temporary directory had a lexical `/var/folders/...` path on macOS, while
resolved package manifests had a `/private/var/folders/...` prefix. The
normal CLI gate resolves its root and passed. The recovery verified that a
fresh `/private/tmp/...` directory was canonical and that a resolved
manifest was relative to its lexical root. The unchanged self-test passed
on its one authorized recovery invocation. No gate, test, or law code changed.

The pending gate reads committed Git blobs. It ran on a disposable local
snapshot (`fa574cae0a8a52a5647ae83dac716e94a4ba76df`) with the exact reconstructed
source tree and Mesh gitlink, before the feature commit. The snapshot is not
the feature commit. Twelve pending documents received no checker verdict.
All 35 executable files retained their original source hashes and unsupported
status; no law was promoted, removed, or relabeled.

## Exact proof

The public law targets `Authorization.authorize(Principal, Action, Project) -> Bool`.
The two fresh native proof artifacts were byte-identical to the earlier
independently authenticated artifact.

- Proof SHA256: `baa0235a348fe9d327f8e4481f397b36987119d4e4bb6454698547f105eef403`.
- Requirement digest: `0b4aa9060c7157cdcf74428059ea725635628f6fddddc92212dd6aa7a1993dac`.
- Obligation digest: `11716e5778adcb491d56ee51988c04136bad33c8c77abd41d556cd1420eeb91e`.

## Retained evidence

The local receipt directory is `~/.local/state/t3-pstack/review-receipts/`.
The first receipt is `bind-t105-guardee4aecba.HOuVPy/`. Its
`SHA256SUMS` has SHA256
`1961dd7b2af4a57a0378affa4e9a43299618809bcbd5d03c75ba4e0ca09b6396`.
It retains the compiled tests, active-law inventories, proof, replay,
normal law gate, and initial self-test failure.

The recovery receipt is `bind-t105-guardbd0bb031.OSnlpo/`. Its
`REPORT.md` and `SHA256SUMS` identify the evidence, exact command exits,
source comparison, and final commit. The raw pending compiler receipts are
in `existing-pending-gate.log`. The original failure remains in
`initial-d20-failure.log`; the separate passing recovery is in
`d20-canonical-recovery.log`.

No route, session, credential, team-management, storage, last-owner, or
production integration was qualified. No deployment or public release was
attempted.
