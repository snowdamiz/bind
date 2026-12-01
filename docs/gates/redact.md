# T1.2.3 — shared Mesh detector catalog recovery

**Status: recovered; focused static checks passed; native qualification
pending.** 2026-12-01.

Source: archived integrated Bind commit
`6459afa605a0cd822415079fd8a4e872e797e668`, restricted to its eight
`lib/redact/` files. Current requirements:
[section 14](../plan/14-privacy-security-compliance.md#detectors),
[T1.2.3](../plan/21-task-breakdown.md) and
[D20](../plan/17-testing-evaluation.md#mesh-laws-check-every-pure-decision-and-tests-still-run).

## Recovered artifact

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

## Local checks run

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

## Hosted gate still required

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
