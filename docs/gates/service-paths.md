# Service-to-path detection (T3.4.4)

**December 1, 2026 — source recovery and focused static checks PASS.
Compiled fixture and law verification PENDING.**

[Section 4: monorepos](../plan/04-code-analysis.md#monorepos-map-each-service-to-path-globs)
· [Implementation](../../lib/indexing/service_paths/)
· [Acceptance criterion](../plan/21-task-breakdown.md#e34-indexer-section-4)

## Contract and fixture

The recovered package consumes in-memory repository-relative package manifest
paths and JSON text, the decoded pnpm workspace pattern list, literal Swift
target facts, and Xcode project directory paths. It returns sorted service
proposals and compiles stored globs into a scope predicate. It performs no
repository reads, network calls, manifest execution, index writes, or job
management. The caller supplies the pnpm and Swift facts and owns persistence
and developer confirmation. No native dependency or CallSite schema change
is part of this task.

A proposal is immediately applicable only if its exact name matches an
observed service ID. Otherwise it awaits developer confirmation. Shared
directories can belong to more than one service. A missing mapping leaves
the whole repository eligible and does not give the service-path alignment
tie-break. Mapped paths require an inclusion and no exclusion.

The original [compiled fixture](../../lib/indexing/service_paths/tests/service_paths.test.mpl)
uses synthetic npm and pnpm workspace manifests, including the following
expected result (in order):

| Service | Include globs (in order) | Exact observed match |
| --- | --- | --- |
| `@shop/Checkout` | `apps/checkout/**`, `packages/logger/**` | yes |
| `@shop/logger` | `packages/logger/**`, `packages/core/**` | no |
| `Reporting` | `tools/reporting/**` | no |
| `core` | `packages/core/**` | no |
| `reporting` | `tools/nested/reporting/**` | yes |

All five have empty exclusion lists by default. These are asserted
expectations, not outputs measured on December 1. The fixture also checks
explicit root selection, exclusion patterns, case-sensitive service and
dependency names, direct (not transitive, dev, or external) dependency
paths, invalid inputs, Swift target facts and Xcode proposals.

The additional [compiled regression fixture](../../lib/indexing/service_paths/tests/decisions.test.mpl)
checks deterministic output under permutations of package manifests,
workspace rules, dependency keys and observed IDs; direct dependency cycles;
the union of npm/pnpm selections with source-local exclusions; exact glob
anchoring and directory boundaries; path length/segment bounds and Unicode;
exclude precedence; root projects and cross-family duplicate service IDs.

## Historical evidence (not a current result)

The package was originally implemented by commit
`17b2804c8bf3f35cb8db3a69ed762d44acacf51f` and recovered from integrated
commit `6459afa605a0cd822415079fd8a4e872e797e668`.
The archived `docs/gates/drift-service-scope.md` in that integrated commit
records that the shared service-glob tests passed on Apple Silicon with Mesh
`61f423a8a32eff8ab929df84c10411b17e5ff088`. That report is historical
corroboration of the recovered glob code only, not a fresh compiled test of
the December 1 fixture or of the current verifier.

## Executed focused checks

Compared the actual recovered implementation and its original Mesh test
file to local Git blobs from `6459afa`, byte for byte. All matched:

| File, relative to the package | SHA-256 |
| --- | --- |
| `path_globs.mpl` | `2cf0190a31588ac807e43cae09cdb554c276ba2e9ff9b258e22fb4db7510e90c` |
| `service_paths.mpl` | `7e24fd3bf2407b7a9e7f76d5b7e49f7cb6ea01e72119461fadaf112738b28f09` |
| `workspace.mpl` | `4dddd007d4b3fd66df6083adeff0d4ad95875b54b482d7f7ed4b2ec16a76347b` |
| `tests/service_paths.test.mpl` | `dcd5e8a7be91df4bb9eeda097cd528dacf4a60d50b236dbc5edec31eafd77987` |

Python's standard-library TOML and JSON readers and local source checks
reported:

```text
PASS package metadata (no dependencies; active law root)
PASS fixture source decisions.test.mpl: 6 valid JSON object literals; 5 test declarations
PASS fixture source service_paths.test.mpl: 16 valid JSON object literals; 5 test declarations
PASS 22 fixture JSON object literals checked (negative non-JSON inputs remain intentional)
PASS declared law targets present in recovered Mesh source (not a verifier run)
PASS package text format
```

The [laws](../../lib/indexing/service_paths/laws/decisions.law) target the
actual path validator, scope predicate and exact-name comparator. The
[proof notes](../../lib/indexing/service_paths/laws/README.md) cover the
remaining composed pure decisions. The laws remain in the active root
until the pinned checker returns its actual classification; no unsupported
verdict is inferred from a missing toolchain. If M17 limitations are
reported for new laws, retain them and the compiled regressions, record the
actual diagnostic and track the required upstream support.

The following two package-specific commands were attempted, but both
stopped before executing any Mesh code:

```text
meshc test lib/indexing/service_paths             # exit 127: meshc: command not found
meshc verify lib/indexing/service_paths --json    # exit 127: meshc: command not found
```

The implementation workspace has no installed `meshc` or initialized
Mesh submodule. No installation, clone, full build, external service,
customer repository, or credential access was attempted. The static checks
establish source recovery and fixture-data validity, not T3.4.4's compiled
mapping acceptance check.

## Required qualification

With the compiler and matching runtimes from Bind's recorded Mesh revision,
run from the repository root:

```sh
meshc test lib/indexing/service_paths
meshc verify lib/indexing/service_paths --json
```

Record the exact compiler revision, actual test results and law diagnostics
before marking the task complete. The tests need only the compiler's local
standard library and the in-memory fixtures; no customer checkout,
dependency installation, or live service is required.
