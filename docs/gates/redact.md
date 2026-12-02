# T1.2.3 — shared Mesh detector catalog recovery

**Status (2026-12-02): local pinned native catalog, classifier, active-law
preservation, and pending-law qualification gates passed.** The fresh
hosted checks and independent review of the updated PR are still required.
The pending structural theorem is not proved. See the latest receipt below.

Source: archived integrated Bind commit
`6459afa605a0cd822415079fd8a4e872e797e668`, restricted to its eight
`lib/redact/` files. Current requirements:
[section 14](../plan/14-privacy-security-compliance.md#detectors),
[T1.2.3](../plan/21-task-breakdown.md) and
[D20](../plan/17-testing-evaluation.md#mesh-laws-check-every-pure-decision-and-tests-still-run).

## Recovered artifact (2026-12-01 source recovery)

| File | Recovery |
| --- | --- |
| `lib/redact/mesh.toml` | Original package metadata; added `[verify] law_roots = ["laws"]`. |
| `lib/redact/redact.mpl` | Exact historical bytes. |
| `lib/redact/redact/lexer.mpl` | Exact historical bytes. |
| `lib/redact/redact/context.mpl` | Exact historical bytes. |
| `lib/redact/redact/personal.mpl` | Exact historical bytes. |
| `lib/redact/redact/secrets.mpl` | Exact historical bytes. |
| `lib/redact/redact/heuristics.mpl` | Exact historical bytes. |
| `lib/redact/tests/catalog.test.mpl` | Exact historical bytes, including all 13 regression definitions and both 200-case generated corpora. |

The public APIs, detector and prefix precedence, policy flags, byte-span
semantics and scalar replacement behavior are unchanged. This module's
privacy detector rules are independent of parser/matcher hole classes.
No miner, ingest or other consumer was changed. The tests use fabricated
values and synthetic controls, not real credentials or personal data.

## Added qualification artifacts

- [`lib/redact/laws/classifiers.law`](../../lib/redact/laws/classifiers.law):
  20 Int/Bool result laws bound to the actual classifier functions across
  Lexer (7), Context (5), Personal (4), Secrets (1), Heuristics (1) and
  Redact (2). The expected sets/count decision do not call the production
  classifiers. Private law imports keep the production API unchanged.
- [`lib/redact/tests/classifiers.test.mpl`](../../lib/redact/tests/classifiers.test.mpl):
  five additional compiled regression definitions. They call the public
  lexer classifiers on every byte and signed boundary/sentinel inputs,
  and exercise private classifier decisions via the real detector,
  configuration and scalar entry points. They are not yet executed.
- [`lib/redact/laws-pending/strings.law`](../../lib/redact/laws-pending/strings.law),
  [`collections.law`](../../lib/redact/laws-pending/collections.law) and
  [`scan.law`](../../lib/redact/laws-pending/scan.law): four pending
  result-law targets for String key/mask decisions, prefix collection
  validation and a bounded byte scan.
- [`lib/redact/laws-pending/README.md`](../../lib/redact/laws-pending/README.md):
  concrete remaining obligations for the other pure functions, including
  ordered/disjoint scan spans, precedence, canonical rendering, UTF-8
  and entropy computation. Tracked by
  [M17 #41](https://github.com/snowdamiz/bind/issues/41). The pending
  root is outside normal verification. No actual new checker rejection
  has been observed, and no active law has been moved.

## Historical local checks (2026-12-01)

Only focused static checks were performed against this recovered
package (Git object reads and Python 3 standard library):

| Check | Result |
| --- | --- |
| Historical tree manifest and byte comparison via `git ls-tree` / `git show` | PASS: restored all 8 paths exactly before adding verification; final 7 MPL files still byte-identical, the only difference in the historical manifest is its verify table. |
| TOML parse with `tomllib` and focused CI package discovery | PASS: original package metadata, exact active root `["laws"]`, and existing law gate discovers `bind-redact`. |
| Catalog inventory | PASS: 13 original definitions with both `0..200` guard loops unchanged; 5 new Mesh regression definitions present. This is inspection, not a detector corpus run. |
| Scalar law binding inventory | PASS: all 20 original scalar classifier signatures, module imports and visibility matched, with no surrogate functions. |
| Finite scalar source comparison | PASS: 5,565 comparisons of actual scalar source expressions, result-law expressions and independent ASCII set/group-count expectations. A restricted source-expression evaluator checked -3 through 259 and signed Int extrema, with both Bool choices for the group-count decision. This was not a Mesh compiler, SMT proof or native runtime test. |
| D20 inventory | PASS: 92 production functions; 20 active scalar laws, 4 concrete pending result laws, 68 other named obligations, M17 #41 referenced. |
| Focused file hygiene | PASS: final newlines and no trailing whitespace in package files. |

## Historical hosted gate requirement (2026-12-01)

The supplied checkout records Mesh gitlink
`61f423a8a32eff8ab929df84c10411b17e5ff088`; the submodule directory
is empty and no native `meshc` is available locally. The recovery
coordinator's final recorded Mesh revision must be used in the hosted
run. No compiler installation, build, worktree, Git staging or remote
operation was performed here.

On the final pinned compiler, run the actual suites and verification:

```sh
meshc test lib/redact/tests/catalog.test.mpl
meshc test lib/redact/tests/classifiers.test.mpl
meshc verify lib/redact --list --json
meshc verify lib/redact --json
```

Record the native results for all detector vectors, 200 positive masks
and 200 unchanged clean controls under guard policy; require successful
verification of the active laws. Run the repository's trusted baseline
preservation, formatting/lint and nightly dual-checker verdict/proof
replay gates against the recorded toolchain. Qualify the pending
obligations when M17 supplies the required checker support.

This receipt does **not** mark T1.2.3's compiled acceptance check complete.
It does not establish full pre-durable redaction, keyed pseudonym
handling, adapter fail-closed behavior, model request guarding, linear
runtime performance, or Mesh/TypeScript/Swift conformance. Those require
their native/integration/cross-runtime evidence. The historical restore
and source-level comparisons are not substitutes for that evidence.


## 2026-12-02 — pinned native law qualification

[Bind #18](https://github.com/snowdamiz/bind/pull/18), tested code commit
`92b95de71d09fb1c563428a010250a1431f8d67d`; exact trusted base
`aab712f180573ddeb6b3069c210e7307252b2c0d`. Both trees record Mesh
`f8050490b4c5729505fa6028deaa2dd2607fb789`. Ubuntu 24.04 linux/amd64
container on the local macOS host, limited to two CPUs, using a retained
hosted toolchain artifact mounted read-only. All six manifest checksums
matched; actual compiler reported `meshc 0.1.13 (git
f8050490b4c5729505fa6028deaa2dd2607fb789)`; compiler SHA-256
`cf1e4cacad5da0c0472c215d871e5a52e10862d303d9e95ee2946bcea938839d`.

The failed [hosted laws job 143165986238](https://github.com/snowdamiz/bind/actions/runs/46794688565/job/143165986238)
reported E0069 for the isolated expected result-law type `Input`.
Inspection of the recorded Mesh source confirmed the legacy binder checks
the expected body without the project type environment. The nominal
named theorem now binds the actual `long_digits` and `byte` declarations,
states the full first-nondigit/preceding-digit/minimum-nine contract through
a maximal-run predicate, and has a real target-specific unsupported
Bytes-model diagnostic. The independent `byte` raw-index obligation and
the authored theorem proof remain open in M17 #41. The public ABI,
production sources, manifest, and existing active laws are unchanged
relative to the previous candidate.

| Check on tested code commit | Actual result |
| --- | --- |
| `meshc test lib/redact/tests/catalog.test.mpl` | PASS — 13 tests, including all detector vectors, 200 generated synthetic positive values masked and 200 clean controls unchanged. |
| `meshc test lib/redact/tests/classifiers.test.mpl` | PASS — 6 tests, including the new scan regression over 39 synthetic strings, 351 bounded views and 2,041 in-view/end offsets; compares against fixture bytes and independently computed run ends. |
| `meshc fmt --check lib/redact` | PASS. |
| Trusted base script `mesh-laws.py inventory`, then `check --baseline` | PASS — 20 redaction classifiers verified, both existing base laws preserved with no changes. |
| Trusted base script `mesh-laws.py check --baseline --proof-directory` | PASS — all 22 active laws accepted by both native checkers; all 22 emitted artifacts replayed with a matched project and independent verdict. |
| `test-mesh-laws.py` and `test-pending-laws.py` | PASS — 19 and 24 self-tests, respectively. |
| `check-pending-laws.py --root . --meshc /mesh/bin/meshc` | PASS — 3 executable files, four bound targets, each target-specific V0003 qualified as unsupported; no errors or active-law migration. |
| Track ownership and diff check | PASS — structuring only; no shared paths or governance changes. |

Pending-law targets remain **unverified**, not proved:

| Actual target | Checker reason |
| --- | --- |
| `Redact.valid_prefixes/2` | Automatic result laws require Int/Bool; List<String> parameter. |
| `<logic>.long_digits_maximal_run/7` | `helper byte: missing checked source owner for kernel model type Bytes` (actual imported byte accessor). |
| `Redact.token/1` | Automatic result laws require Int/Bool; String signature. |
| `Redact.Context.key_detector/1` | Automatic result laws require Int/Bool; String signature. |

The scan theorem inventory and verification report agree on requirement digest
`476c0e942995702d80fa8952f1a4babbd96f506c56709036ce50c2cacec1dea6`.
This is a binding and unsupported-model receipt, not a theorem proof or
validation of all downstream logic checking. The full independent byte-view
contract and proof still need model support and actual qualification.

Raw local receipts retained in `/tmp/bind-pr18-qual/`:

| File | SHA-256 |
| --- | --- |
| `qualification.log` | `7f3522cce17a2bd0a78a5b066b2ff8a20a3c771508c5cea70c66b02c1c52a5e4` |
| `pending-gate.jsonl` | `b40ed5b1f879cca3c579125429e4019d5ec7036f534df2617a3d34bcb1f4e82e` |
| `active-gate.log` | `b925a592e544beddd06c007320207faf68e539595c258d137aa81eae866eba4a` |
| `base-inventory.log` | `2446ed01671cebaa30b5bff13f23b330b66d50e431110edd3e96bea2a72ccb80` |
| `dual-proof.log` | `6c8b7b6e744d2fbefaa29330a5925518b708c9c35ebe1b685870903717d70b56` |

The task's native catalog check is satisfied locally on this source.
No task checkbox is advanced here: fresh hosted checks and independent
review are outstanding. Per-project policy loading, keyed pseudonyms,
gateway/LLM fail-closed adapter integration and cross-runtime qualification
remain separate work. The D19 candidate is not changed.
