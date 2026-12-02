# Service-to-path detection (T3.4.4)

**December 2, 2026. Compiled task fixture PASS on the exact D19 pin.
All three new law obligations qualify as unsupported. Hosted checks and
independent review remain pending.**

[Section 4: monorepos](../plan/04-code-analysis.md#monorepos-map-each-service-to-path-globs)
· [Implementation](../../lib/indexing/service_paths/)
· [Acceptance criterion](../plan/21-task-breakdown.md#e34-indexer-section-4)

## December 2 qualification

- Integration parent: `bind/clickhouse-backup-gate` at
  `7f1cdef8c3ea86a32e62e11a51a037a2726182dc`.
- Original PR #62 head: `e69a0311612e6df355836f3f6c1285dd8e101753`.
  The candidate merges the specified parent without rewriting the original history.
- Mesh gitlink and compiler: `768c8edf54514d732982a986853ab7a8d55eeb86`,
  `meshc 0.1.13`. All six published artifact checksums matched.
  The Linux x86-64 compiler and runtimes were mounted read-only from
  `/tmp/bind-pin-768c8edf.t7HxLL/` in a local amd64 Docker container.
  The package ran in a disposable copy with networking disabled. No
  source build, repository access, or live service was needed.
- The three recovered implementation files and both test files are
  byte-identical to the original PR head.

`meshc test lib/indexing/service_paths` passed all 10 tests across two files.
The compiled fixture asserts all five expected service proposals listed
below, their ordered direct dependency paths, their exact observed-name
flags, and their mapped scope behavior. The second fixture checks
permutations, cycles, union and exclusion behavior, Unicode and path
bounds, glob boundaries, Swift package targets, and Xcode projects.
[Raw test output](service-paths/20261202/compiled-tests.txt).

### Law binding and qualification

The original law used comma-separated target imports, which the pinned
parser rejects with `P0201`. Splitting the imports exposed the missing
nominal context. A corrected contextual result law for the actual
`ServicePaths.path_in_scope` returned `V0101`: the legacy contextual
binder requires Int, Bool, or tuple fields, and `MappedScope` contains two
`List<PathGlob>` fields. That is a binding failure, not proof-model
unsupported.

The `logic` law format inventories the full scope requirement as one
named theorem. It imports the actual Mesh functions and types
and compares the actual predicate with a recursive include-union minus
exclude-union reference. The two existing scalar-shaped law bodies are
unchanged. The pending gate checked each file in its own disposable copy.

| Actual requirement | Inventory | Verify | Pending gate |
| --- | ---: | ---: | --- |
| `PathGlobs.valid_repo_path/1` | 0 | 1, V0003 | qualified-unsupported |
| `ServicePaths.compare_text/2` | 0 | 1, V0003 | qualified-unsupported |
| `path_in_scope_matches_reference/2` | 0 | 1, V0003 | qualified-unsupported |

The first two require String parameters outside the automatic result-law
model. The scope theorem reaches model admission, which reports a missing
checked source owner for the String type at the actual PathGlob import.
No proof is claimed for these three requirements. The full scope
requirement remains executable in the pending root, without an open
proof goal or a substitute implementation.
[Law qualification receipts](service-paths/20261202/pending-laws.jsonl)
and [decision obligations](../../lib/indexing/service_paths/laws/README.md).
The new package has no executable active laws. The trusted parent
inventory and candidate gate both ran with the exact same compiler and
the parent's unchanged gate script. All 26 active laws across five
parent packages verified with preservation intact. The gate replayed
all 26 emitted proof artifacts against the candidate with independent
verdicts and matching project identities. The isolated pending helper
also accepted all nine executable files, covering 22 targets in the
committed archive. See the [active law gate](service-paths/20261202/active-law-gate.txt)
and [integrated summary](service-paths/20261202/integrated-summary.json).
These receipts identify source commit
`e89f75de709da92addc3475eab192c7707eeed0b`.
The subsequent receipt-only commit changes no executable source or laws.

The task's named mapping check ran successfully. This does not mark the
task integrated or authorize merge ahead of the D19 and earlier layers.
Fresh independent review and hosted qualification of the final PR
head remain required.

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

All five have empty exclusion lists by default. These asserted expectations
passed in the December 2 compiled run. The fixture also checks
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

## December 1 source recovery checks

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

The original laws target the actual path validator, scope predicate and
exact-name comparator. The
[proof notes](../../lib/indexing/service_paths/laws/README.md) cover the
remaining composed pure decisions. The laws remained in the active root
until the pinned checker returned its actual classification. A missing
toolchain did not establish an unsupported verdict. If M17 limitations are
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

## Rerun qualification

With the compiler and matching runtimes from Bind's recorded Mesh revision,
run from the repository root:

```sh
meshc test lib/indexing/service_paths
python3 scripts/ci/mesh-laws.py --root . --meshc "$(command -v meshc)" check
python3 scripts/ci/check-pending-laws.py --root . --meshc "$(command -v meshc)"
```

The repository hosted law gate also uses a trusted baseline and checks
preservation. Record the compiler revision, actual test results, and law
diagnostics before marking the task complete. The tests need only the compiler's local
standard library and the in-memory fixtures; no customer checkout,
dependency installation, or live service is required.


## Current exact ordered restack (2026-12-02)

Source `17e3df76b07a6f924eef69e65f25b800cf19710d`, ordered
parent `72fb3faebd75c0cf1e6ec28c0e3b5bec3ecaa835` (#25), inherits
actual main with #63 and the R8 #13 candidate. Mesh
`284e8485a86bb2f172521bd54f7b6b5b37135090`.
The original independently reviewed task patch and this restacked
task patch are byte-identical, SHA-256
`4714ae13cfc39db7b40646843ea78dafb299dd3449d1a1ca26979b714acac6d1`.

Using the checksum-verified exact-pin Linux compiler/runtime in a
network-disabled Linux/amd64 container, all 10 native regression
tests passed. The trusted exact parent gate preserved and verified
all 54 inherited active requirements; the strict pending gate passed
with all three service-path targets genuinely unsupported (22 total
targets in nine executable files). No new proof or changed
requirement is claimed. Ownership passes for structuring only.

Raw local receipts `/tmp/bind-pr62-ordered-receipts.KqSvz9`:
`compiled.log` SHA-256 `a6b1a6fada6ed8cada84fd77327dc63bf911c20fc42d465b054a41060a1e2b6e`;
`active-preserve.log` SHA-256 `34d9214e0b5d1a9e5bd232aa3dda931f04cc7613e910ef82211a9faa1386b2c5`;
`pending.log` SHA-256 `a757b0f02654995dd2dc348f6425bfe503c83b7166ce1491df3ae34fa4bbf480`.
Fresh integrated review and hosted qualification remain required.
