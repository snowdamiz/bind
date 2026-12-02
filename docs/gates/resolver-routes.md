# T2.2.2: resolver route qualification

Local, unpublished candidate qualification on 2026-12-02. This is a
compiled routing check, not a hosted loader or storage qualification.

## Verified source and toolchain

- Actual Bind main: `e1bd8002faab550a0f30a6369fc5478d24973550`.
- Recovered PR [#46](https://github.com/snowdamiz/bind/pull/46) head:
  `be6cbd08275d761208450f7c4b15630a863a1a76`. Applied its resolver
  commit `745e940df284f6a7c5d47b45217fd8e60abb6424` to actual main
  with the candidate gitlink. Production resolver and historical fixture
  sources are byte-identical to that PR.
- D19 candidate [#65](https://github.com/snowdamiz/bind/pull/65) head:
  `3679671956a07493ab82ca4545d150108cbfc753`. Candidate Mesh pin:
  `768c8edf54514d732982a986853ab7a8d55eeb86`.
- Tested local source commit: `9e63c847124b6f72b464201be727ac613f19fc09`.
- Toolchain: `meshc 0.1.13 (git 768c8edf54514d732982a986853ab7a8d55eeb86)`,
  LLVM 21.1.8, x86-64 Linux. Existing artifact mounted read-only in
  an isolated Linux/amd64 container (`--network none`) on the Mac.
  All six entries of its SHA256SUMS verified. Compiler and archive digests:

  | Artifact | SHA-256 |
  | --- | --- |
  | `bin/meshc` | `ec07710cfa47e1049e86e6238bba3ba2193cc1b4623d77e7d963faf4e91fd33b` |
  | `lib/libmesh_rt.a` | `c13cd0a4e2e01e3139eeaaaaa929dfc6988d1ec1e33f160e48cd56de207f8dcb` |
  | `lib/libmesh_test_rt.a` | `95d890984f0fb19ad26a5192fc272038dea24fbb78cb52984ecfc00df80bd95f` |

No compiler rebuild, live store, or network access from the test
containers. Source was exported from the tested commit; the pending-law
gate read the committed blobs itself.

## Native regression and fixture

The initial candidate run no longer reproduced the old f805049
`I0001` unsized `HoleClass` in `Matcher__normalize`. Six resolver tests
passed and the original fixture compiled and ran. The route-keys test
initially failed because the source string consumed the JSON quote escape.
The corrected ordinary string supplies the escaped wire key `a\"` without
changing the expected SHA-256 or routing implementation.

`python3 scripts/ci/test-mesh --root . --meshc /opt/mesh/bin/meshc`
then exited 0 on the tested commit:

| Suite | Passing tests |
| --- | ---: |
| health | 2 |
| matcher | 18 |
| OTLP retry | 3 |
| parser | 30 |
| raw records | 7 |
| resolution | 6 |
| route keys | 5 |
| slots | 12 |
| **Total** | **83** |

Both standalone consumers compiled and executed: the parser consumer
printed `parser dependency matched`; the unmodified historical resolver
fixture printed:

```text
records_by_route {"edge":1,"sdk_template":1,"sdk_template_new":1,"callsite":1,"object_shape":1,"prefix_tree":1,"miner":1}
```

Its assertions also exercise service/project/snapshot checks, exact issued
edge versions, SDK registration and hash collisions, release-specific
call-site spans and restricted misses, canonical object paths, and typed
capture offsets. This satisfies the local T2.2.2 route-count fixture
criterion. It does not qualify the hosted consumer, persistence, or live
admission authority.

## Verification

Both active laws (Resolve.edge_version_allowed and
RouteKeys.sdk_arity_matches) verified. `meshc verify lib/registry/resolution
--json --verdict --emit-proof <dir>` exited 0 and emitted two artifacts.
Each `meshc replay <artifact> --project lib/registry/resolution --verdict
--json` returned status `verified`, `project_match: matched`,
`independent_verdict: true`, and assurance `native_second_checker`.

The original pending `keys.law` failed inventory with E0004 for the FNV
reference's `product` binding. Naming the subsequent tuple expression
fixed the syntax without changing the two-limb formula. The checked-in
`scripts/ci/check-pending-laws.py` then exited 0 on the committed tree.
All four resolver pending result laws inventoried successfully, and
verification returned exit 1 with one exact target-specific
V0003 (`law-unsupported`) diagnostic per target:

| Target | Unsupported signature |
| --- | --- |
| Resolve.same_literals | `(List<String>, List<String>) -> Bool` |
| RouteKeys.compare_keys | `(String, String) -> Int` |
| RouteKeys.sdk_literal_hash | `(List<String>) -> String` |
| RouteKeys.string_array | `(List<String>) -> String` |

No law was falsified, silently skipped, or verified in the pending root.
All 11 existing slot pending laws also qualified as unsupported. The
remaining documented non-executable resolver obligations have no checker
verdict; they remain tracked under M17.

The landed main gate `scripts/ci/mesh-laws.py` separately inventoried the
actual main source and checked all active candidate laws with preservation:
exit 0, health and retry requirements preserved, and both new resolver
laws verified. That local run used the **candidate** compiler for both
trees; it is not a substitute for the hosted gate's independently built
base-pin compiler while main remains at f805049.

## Handoff

Local raw receipts and proof artifacts:
`/tmp/bind-pr46-resolver.nCD0uX/` (`receipts/`,
`resolver-proofs/`, `main-baseline-candidate-pin/`).
The original failure receipts are retained alongside the corrected results.

D19 #65 was not landed at qualification start. Do not publish a feature
branch with its unmerged pin. Retarget after D19 lands, require fresh
independent review (including the protected test-runner change),
`shared` ownership label, and current hosted required gates. The local
ownership simulation with `shared` passed; it does not replace that review.
No PR was altered and no task checkbox was changed in this unpublished work.
