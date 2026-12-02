# T2.1.6 public differential core consumer relocation (unpublished stage)

## Scope and independent source boundary

This is a separate local stage from R4 Bind
`07a5bec11255dc6d65a05a5f996ef326942d2073` on
`t3/pr47-consumer-relocation-stage`. Do not publish this stage as-is.
The R4 source/qualification branch remains unchanged. The existing
recorded Mesh gitlink is
`749fab8e1137305258015af2b7b7a27632bf06e3`.

Plan §5/§17 puts the generator, vectors and comparer in Bind-OSS.
The independently reviewed public placement commit
`b8d04fd26a6793ff99e3457960c8b1eb63ef706a` is temporary staging
source, **not** the final merged public TS/reference correction.
The four removed Bind modules are byte-identical at R4 and that public
commit:

| Public source | Git blob |
| --- | --- |
| spec/differential/canonical.py | 237109867f687a020826648caa4810f5a490fa6a |
| spec/differential/constructed.py | 683b975957784c193935ebfc4bf727e2a18f2386 |
| spec/differential/generator.py | ce1194fddf8b9a60a789c364d822f007df4c2fe1 |
| spec/differential/comparer.py | a52f7fd23e8775dadaa593c39f8d13e7f7724418 |

Temporary tree identities: `spec/differential`
`61b5f07c0ef64439de293c73e4feb6c08bab3dc9`, `spec/vectors`
`37fba62080d2a8308e15a3b7fe85176cac5272b5`, `runtime-ts`
`fce09e5a7906f7dd0bcbefaa1a238cd90f8e09aa`.
These are actual Git objects, not guessed pins. The temporary
`public-pin.json` has `publication_ready: false`; even an accidental
hosted run fails at the pin selection step before public checkout.

## Consumer audit

* The four core modules are deleted in Bind. A single small Bind-specific
  checkout verifier reads the explicit absolute `BIND_OSS_CHECKOUT`,
  requires its real Git root, matches HEAD and all three trees, and
  verifies the four actual source byte strings by Git blob hash. It
  executes those already-verified bytes in dependency order, not an
  import-path search or cached bytecode. A conflicting preloaded module,
  mismatched root, missing or modified file, and a symlink substituted
  for pinned bytes are rejected. No runtime fetching or fallback copy.
* The golden suite path is bound to the same Git checkout; selected
  files must match tracked Git blob identities, and selecting the full
  suite directory requires the exact pinned inventory. The Mesh
  conformance shell entry point derives the checkout from its actual
  suite path and rejects a conflicting configured root. The direct
  Mesh comparison CLI and SQL fixture runner also validate their suite
  inputs. Private SQL-only fixtures still load the same public strict
  comparer even with no public suite arguments.
* Both `mesh-laws.yml` and `parser-differential.yml` read the same
  single pin after the candidate checkout, use that revision in the
  public checkout step, verify source identity, then pass the same
  absolute checkout to all consumers. This includes Mesh normal and
  GC-stress comparisons, option/comparer tests, differential harness
  tests, golden/self-check/historical/timed fuzz, and direct replay.
  The actual tracked TS tree is byte-checked before pack and before
  direct CLI runner use; staged/modified or untracked runtime source
  is rejected (ignored build output is not part of the source tree).
  Arbitrary locally supplied runner binaries remain the caller's
  responsibility, as before.
* Reusable callers with `checkout_ref` read the pin from that exact
  candidate checkout. D19 still takes its original 600-second route;
  the ordinary PR default and optional PR 3600-second selector and
  scheduled 3600-second route are unchanged. The duration-expression
  test matrix passes. No D19 caller file is present in the R4 source
  or the inspected actual parent a6cb60c; no external orchestration
  configuration was modified.
* Historical seed names, index mapping, fuzzer profile and oracle,
  all comparator semantics, refusal controls, four seeded negative
  controls, and case sequence remain exactly in the four public
  modules; their blob identity proves this relative to R4. Historical
  reproducers/seeds replay against the current verified core. An
  arbitrary historical `--bind-oss-ref` provenance override is no
  longer allowed. Reports include the actual public tree identities.
  Local README instructions use the absolute pinned checkout;
  historical qualification receipts are preserved as history.

## Offline evidence

A disposable Git identity scaffold, with read-only object alternates
pointing to the existing local public repository, materialized only
49 actual tracked source and suite blobs (2,878,155 bytes) from
`b8d04fd`. No Git worktree was registered, no public checkout was
modified, and the disposable directory was removed.

* 42 Python differential/conformance/checkout tests passed (all 35
  former tests retained, including revised exact-public-pin and
  direct canonical CLI expectations; seven added source-trust tests).
* All eight private fixture option/canonical-comparison tests passed.
* All 522 private fixture objects and their sequence were identical
  to R4 (fixture generator AST unchanged); the pinned public corpus
  still contained all 777 vectors.
* Real dirty and missing core, golden suite and runtime files were
  rejected in the disposable checkout. Extra untracked TS source,
  missing absolute root, incorrect Git HEAD, mismatched trees/blobs,
  alternate suite, shadow modules and conflicting cached modules have
  negative controls. The staging CI ref selector rejects
  `publication_ready: false`. Shell syntax and diff whitespace checks
  passed.

These are source, import, comparison and fixture-data checks, not
actual compiled parser qualification.

## Publication prerequisites and current hold

Per the coordinator's report, the actual R4 branch-only hosted
Mesh/ClickHouse run 46884266396 was at combined Bind candidate
`c1e17fa07a32103f835787ec3b083d49f211c282` over actual main
`a6cb60caeba8a5603b0090b4e31f6142b1166123` with the identical R4
patch. Candidate/toolchain job 143471148776 failed before runtime at
two E0004 undefined `verify(...)` calls in
`lib/parser/tests/json_string_cast.test.mpl`. The test-only fix is
owned separately; this relocation stage does not edit that test
module or alter either R4 source or the actual qualification branch.
The actual hosted hold and all further parser runtime checks remain.

Before publishing this stage:

1. Land and independently verify the final Bind-OSS placement and
   TS/reference correction. Read that actual landed commit C and its
   exact Git tree IDs via `git rev-parse C:spec/differential`,
   `C:spec/vectors`, `C:runtime-ts`, and each of
   `C:spec/differential/{canonical,constructed,generator,comparer}.py`.
   Reconcile any changed core semantics by review rather than assuming
   placement-only byte identity still holds.
2. Replace **all** temporary fields in
   `evals/parser-diff/public-pin.json` with those reviewed landed
   identities, then set `publication_ready: true`; both workflow
   checkouts and all consumers use that one file. Remove the temporary
   staging warning from the live README (this historical receipt stays).
3. Integrate the separately qualified R4 correction and actual main
   changes (including #23 if applicable) without losing any source
   or receipts. Independently review the protected-workflow and
   cross-track change; qualify the actual merged candidate source.
4. Run the strict actual current Mesh/SQL normal and GC-stress corpus
   and private fixture checks, law checks and all required checks.
   Run the current public TS golden/reference tests, differential
   self-check, historical seeds and actual hosted 3600-second fuzz,
   plus D19 qualification with its unchanged duration requirements.
   Do not infer runtime agreement from the offline Python checks.

This staging work does not resolve the separately tracked #45 numeric
domain decisions or residual transform re-entry gaps. No source
build, install, container, runtime runner, push or PR mutation was
performed in this stage.
