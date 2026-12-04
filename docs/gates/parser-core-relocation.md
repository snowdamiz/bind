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

## Final landed pin and R5 composition (local candidate, 2026-12-02)

The temporary stage `cac0dd03b8900a8b07def4bcfd0caab321def6ee`
is preserved on its original local branch. Its exact patch was
cherry-picked as `e92ac0f` onto the independently corrected R5 source
`4695edef68bff9e07c79243de9f6005fcaf0e600` (parent
`c1e17fa07a32103f835787ec3b083d49f211c282`). Both migration commits
have stable patch ID `06e9f25c094388e2abdc78bc5d3868b2f49bdcb0`.
The R5 combined ancestry retains actual Bind main
`a6cb60caeba8a5603b0090b4e31f6142b1166123` and prior remote #47 head
`03ac762f99fababb5d746baf40a12757e6b0370a`. The R5 test-only change
defines the missing local fail-closed `Unit!String` helper; no assertion
or production parser code was changed by that correction.

Public Bind-OSS #10 merged at 12:59 UTC on 2026-12-02. The remote
`refs/heads/main` was independently read using `git ls-remote`, then
only its exact commit was fetched without updating the public author
branch or FETCH_HEAD. Actual public main and merge commit:
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`, tree
`8012aacbe0eab37eb142185245b47af3147634a7`. The actual merge has the
reviewed head `2ed466f1f30e3a868c1e01e45386288a8774da38` as second
parent and the same exact tree as that reviewed head. The coordinator's
hosted receipt reports the synthetic qualification head `b0249c85`
also had this tree; that synthetic object was not fetched locally.

The landed object verifies these exact source trees:

| Tree | Git identity |
| --- | --- |
| spec/differential | 61b5f07c0ef64439de293c73e4feb6c08bab3dc9 |
| spec/vectors | 237d295a0f98a8f52609904f37b9d33b93f5c3f4 |
| runtime-ts | 898a168a0e8a6c22a9b1d02885f70ecafde27e06 |

All four landed public core blob IDs remain exactly the ones listed
above. `public-pin.json` now records this actual landed revision, all
three actual tree IDs and the four verified blob IDs, with
`publication_ready: true`. This enables the normal hosted pin
selection; it does **not** assert Bind runtime qualification.

### Reported public hosted evidence

Coordinator supplied actual Bind-OSS [run 46886242926](https://github.com/snowdamiz/bind-oss/actions/runs/46886242926)
at the reviewed tree, 3/3 jobs passed:

- [Spec job 143478057377](https://github.com/snowdamiz/bind-oss/actions/runs/46886242926/job/143478057377):
  102 tests; 933 deterministically generated vectors, 905 SQL-supported
  and 28 documented refusals.
- [Runtime job 143478056647](https://github.com/snowdamiz/bind-oss/actions/runs/46886242926/job/143478056647):
  actual build/typecheck, 101 tests, compiled CLI against all 933 golden
  vectors and six shared core tests; 700 generated cases, 337 matched
  with 850 independently expected fields and 363 envelope-only;
  zero disagreements and all four seeded controls caught.

These are public-job receipts supplied by the coordinator, not a
local TS build or Bind private-run receipt. Actual R5 Bind branch-only
[run 46885691957](https://github.com/snowdamiz/bind/actions/runs/46885691957)
has candidate/toolchain and laws passing per the coordinator, with
conformance still running at handoff. Do not claim its pass, and do
not infer a new 933-vector Bind pass from the public runtime tests.

Fresh independent full-source and protected-workflow review of the
final composed candidate is mandatory. After R5 actual conformance
result, the coordinator will publish the existing #47 with
`parser-full-qualification` set before push; current actual hosted
strict 3600-second PR differential, all current required checks,
independent controls, normal/GC-stress Mesh and SQL conformance on
the 933-vector pin and full private fixtures remain mandatory.
No push or PR mutation was made here.

### Offline recheck against the final landed pin

A second disposable Git identity scaffold materialized 56 exact landed
source/suite blobs (3,850,179 bytes), with the same bounded read-only
object access. All eight former golden suite blobs are byte-identical;
the two appended suites bring the actual public count to 933. Every
expected result passed strict canonical self-validation, and structural
SQL classification counted 905 supported and 28 documented refusals.
All 522 retained private fixture objects are unchanged in sequence
relative to the actual R5 correction (fixture generator AST identical).

- Bind differential/conformance/checkout Python: 42 passed.
- Bind private SQL fixture harness Python: 8 passed.
- Landed public shared-core Python: 6 passed, including exact seed
  mapping/oracle coverage digest controls.
- Node 26 native source-only check: the actual landed
  `runtime-ts/src/float-text.ts` and independent
  `spec/scripts/lib/float-text.mjs` functions agree with all 20 retained
  private binary64 patterns, and the independent source-number JSON
  lexical control preserved 1.00, -0.0, exponent spelling and a wide
  exact integer. This was not a built or packed TS CLI.
- Final pin selector emits the actual landed SHA; modified/missing
  actual core, suite and runtime-source blobs were rejected. Workflow
  YAML, shell syntax and diff whitespace checks passed.

The scaffold was removed. No Mesh compiler/runtime, ClickHouse server,
npm install or TS build was run. No generator/comparer source differs
from the R4 core; no private fixture definition or R5 test/production
parser source differs from the R5 correction. Pending runtime evidence
and independent review are not replaced by these offline results.

## Private raw-input transport correction (local source, 2026-12-02)

The source review of `2c1da009b8b6a2fa026176720188fdbb368da827`
found that mathematical JSON decoding was being reused as the runtime
input encoding. The pinned suite's lexical record is part of the test:
`4.2e1`, `1e-6`, `1e21`, `5e-324` and the fixed scientific-tie
decimal were changed by the prior transport, including three tokens
in each nested-record case. Both suite 08 duplicate-member inputs also
lost the earlier member. Changing expectations or the public comparer
would not repair that defect.

The private `input_transport.py` boundary validates complete suite,
vector, input and replay envelopes with JSON grammar/source spans.
It retains a raw input string independent of the decoded mathematical
value, binds it with the actual pinned comparator, and transports
exact source bytes to both CLI adapters and exact object/args
fragments to both SQL adapters. Text lines remain decoded strings.
The CLI chunk calculation accounts for the complete serialized UTF-8
suite, including raw whitespace and multibyte characters. Golden
reproducers preserve the validated source across the shared formatter;
golden cases are not shrunk and source-less historical golden artifacts
are rejected rather than silently normalized. Synthetic generation,
minimization, canonical comparison, expected results and private fixture
overrides remain unchanged.

### Offline source receipts

The tests used the same verified landed public revision
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`, exact public trees and
four exact core blobs. Only the necessary source blobs were
materialized in a disposable local Git identity scaffold. A separate
recursive JSON span oracle checked all 933 vectors (777 retained plus
156 new) against the actual input files constructed by the two CLI
adapters and the hex literals constructed by the differential SQL
adapter. The conventional SQL adapter's transport helper was checked
for all 933; its actual query construction was inspected for all 905
supported vectors, and its 28 documented refusals were checked to
issue no SQL query. Transport tests substituted process/query outputs;
these are not runtime or ClickHouse results.

- All 51 private differential/conformance/checkout Python tests passed
  (the previous 42 plus nine new targeted raw-transport tests).
- All eight existing conventional private SQL Python tests passed;
  all 522 private fixture definitions are unchanged and the actual
  fixture generator AST equals the exact parent.
- All six public shared-core tests passed, including the seed mapping
  and oracle coverage controls.
- All 16 previously altered suite 10 structured inputs and both
  suite 08 duplicate-member records were checked explicitly. The
  source/transport SHA-256 aggregate of all 933 input fragments
  (ordered UTF-8 strings with unsigned 64-bit big-endian length prefixes)
  was `2f5a59eca62f2c4aabed3e8cf7e9490e1fa90e5edd5843bb1769c9fa93017b9f`
  on both sides. The analogous ordered SQL body/args aggregate was
  `8586f5de2511eff397814a624944331b556747efc0957863b8cc6f48226f5f60`
  on both sides.
- The actual Mesh chunk byte sizes were 179363, 225788, 595728 and
  339358 (1,500,000-byte cap); TS chunks were 405080 and 935015
  (4,000,000-byte cap). Boundary controls covered exact caps, UTF-8,
  whitespace and oversized rejection. Golden serialized replay
  covered nested numeric spellings and duplicate members.
- Raw local receipts (under the isolated implementation checkout's
  `.build/`, not hosted artifacts):
  - `r5-raw-identity.txt` SHA-256
    `823b87796336144800529c5c26b68557991b416db82b4bc591fe7faaecb382d7`
  - `r5-raw-targeted.txt` SHA-256
    `e1aa21ff7c768775022f7f99daccf156339385d750f60e42cdd3c7e26e74b355`
  - `r5-raw-all-tests.txt` SHA-256
    `dec16290d8d4219a80473c0348cab1745c2bbfd4a7e7e8a43fb58d969d7f5f38`
  - `r5-raw-private-tests.txt` SHA-256
    `4980347018faa09591ce3febcfd344c3b204a82295f641ecfb85f3d0ec35a27f`
  - `r5-raw-public-tests.txt` SHA-256
    `cc09ea569b74fa9cc6ed3f0a26d2e9a4596351830c5d0fe0c68b7a38750beac2`

The coordinator supplied the prior branch-only R5 hosted receipts at
`4695edef68bff9e07c79243de9f6005fcaf0e600` and Mesh
`749fab8e1137305258015af2b7b7a27632bf06e3`: toolchain job
143476142112 ran all seven `json_string_cast` tests (7/7), and
laws job 143476508359 verified 63 active laws with project replay.
The strict pending receipt 15606281217 (SHA-256
`d751bf4cc729c03b21af102cd0c37d13fc3c7d958bf7b86877ee99bef44c7d79`)
was independently parsed as 24 files / 54 targets, zero errors.
Conformance job 143476508524 remained running at the handoff.
These are scoped historical receipts, not a trusted base-preservation
receipt or a qualification of the 933-vector composed candidate.

No compiler, installed runtime, service, container or forge mutation
was used for this transport correction. Fresh independent full-source
review, current-base required checks and trusted law baseline, actual
normal/GC-stress Mesh and SQL conformance including all 522 private
fixtures and the 933 public vectors, real strict three-runtime golden
and seeded controls, historical seeds, and the 3600-second strict
hosted differential run remain required. The #45 numeric-domain
policy and existing gate requirements remain unchanged.

## Split conformance timeout fallback (2026-12-02, source-only)

The retained raw conformance logs for the exact old-pin R5 run
46892284580 and published R6 candidate `bdf318449eea03aa543cd7d5338da01ebb48b17a`
both show normal success: 10 suites / 933 Mesh golden vectors, and
ClickHouse `evaluated=1425 refused=30 failed=0` (933 public plus 522
private fixtures). On R6, the log identifies the synthetic checkout
`119f2de` merging that head into `9c1e6173`, the exact public commit
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`, and the same-run
`mesh-toolchain-ebd49fece6a0d000604eb2c4c7e4b1b20c587469-linux-x86_64-laws-candidate.tar.gz`
artifact (ID 15614626725, expected SHA-256
`c1cd61144629d1d6e63493fad0cccf66a361e7094f90f2f4033fa0cead63dd30`).
The landed #22 commit `8194b459e1d006babcfe783425bb66a00edb1fca`
has tree `69d8dbd4242a038f5a20fb4a3b01cf7569855aa7`, identical to
the staged first parent.

The old/new logs record respectively 1511.109 / 1553.175 seconds
from first runner log to normal completion, followed by
900.647 / 858.724 seconds until cancellation. Each GC phase passed
suites 01–03 (259 vectors), then was canceled during suite 04 at the
reported original 40-minute job timeout; no full GC verdict exists.
The coordinator reports R6's other 13 checks successful, including
the actual strict 3600-second differential. This receipt does not
claim a mismatch, a full GC pass, or a new hosted result.

The fallback keeps the original candidate/trusted/laws jobs and
strict differential exactly unchanged. Two sibling jobs each have
the original 40-minute bound and run unconditionally after the same
successful candidate toolchain, with the exact same candidate/public
checkout, public pin selector and artifact download. Their common
shell entry point preserves the original suite/runtime byte checks,
tar identity, checksum manifest, pin check and runtime libraries.
Normal retains the pinned ClickHouse service, all normal Mesh and
SQL fixture tests. GC stress retains the full Mesh corpus, focused
parser tests, consumer build and execution with `MESH_GC_STRESS=1`;
no ClickHouse service is necessary for that original `--mesh-only`
lane. The original required `conformance` check is now a fail-closed
join which requires success from both siblings (not merely an
unfailed normal lane). There is no skip, reduced case scope,
retry, changed duration, timeout increase, or continue-on-error.
Whether the entire stress lane fits 40 minutes independently must be
established by its actual hosted run.

Offline source equivalence and five static/command-boundary tests
passed, including the full 25-combination join status table, five
candidate dependency results, failure propagation at every original
command, and checksum/pin mismatch rejection. The tests execute the
real shell wrapper against recording stand-ins and a tiny synthetic
archive; no Mesh compiler or ClickHouse execution is implied.
The 720-case duration truth table also passes. The parser source,
laws, expected outputs, raw transport, 933 public vectors, all 522
private fixtures, and the full strict differential workflow are
unchanged. Prior exact raw/expected/fixture evidence remains applicable
to those unchanged bytes, not to hosted runtime execution of the split.

Local receipts in the isolated checkout:
- `.build/r7-source-equivalence.txt` (includes both actual raw log
  SHA-256 values, timings and exact prior command sequences).
- `.build/r7-split-static-tests.txt`, `.build/r7-duration-tests.txt`.

This local fallback requires fresh protected-path and full-source
review and current hosted qualification. Do not treat the R6
3600-second pass as a run of the new workflow.

## Fixed whole-suite GC workers (guard 1fd38e40, 2026-12-04)

The independent second-timeout audit at
`~/.local/state/t3-pstack/review-receipts/bind-pr81-guarddb24eee7-47352418921-attempt1/AUDIT.md`
(SHA-256 `e10e9b30d1f5635c952051ac3a9cec2852536d7b5201c336291a29e5a8dd1f4e`,
manifest `6df16c3933d29da2cc19ac8283c2cf0bf9eb5dadff97b10047875d773b3bd920`)
records two independent runner-acquired 40-minute GC timeouts for #81:
[47342006501](https://github.com/snowdamiz/bind/actions/runs/47342006501)
and [47352418921](https://github.com/snowdamiz/bind/actions/runs/47352418921).
Both completed suites 01–09 (868/933 vectors); neither completed the
whole GC lane, compiled tests and consumer. The mandatory aggregate
failed in both runs. The identical candidate toolchain archive and
conformance source passed for #78 and #82 on other acquired runners.
No parser or fixture defect was demonstrated. This is a separate
necessary evaluation-track blocker correction, not a retry of #81.
It is based on Bind main `c14f56a896c7c635be0acf29a94ff5cc611464a3`
(tree `b47aa87b71989e20e65b38bff9fc49161d4c1f07`) and Mesh pin/upstream
`946f6a0c02c6966c40be03ca0f84cb4d2443444b`.

Each named GC worker independently uses the same exact candidate
checkout/ref, reviewed public checkout, candidate toolchain artifact,
checksum/pin validation, both runtime libraries and `MESH_GC_STRESS=1`.
The assignment in `scripts/ci/parser-conformance-shards.py` covers the
entire pinned public suite tree `eb2727a64a59937dd354104f26d8b0cf69aa6963`
exactly once. Each worker verifies the entire public checkout and
suite inventory, including the tracked suite blobs, and separately
verifies its selected whole suites. Unknown selectors, stale tree or
membership, and non-exhaustive or overlapping assignments fail. A
changed public suite tree needs an explicit reviewed assignment update.
Each worker compiles the same parser and executes the unchanged strict
per-suite comparer against the original files, without splitting or
rewriting individual vectors.

| Worker | Whole suites | Vectors (verified pinned inventory) | Additional unchanged GC scope |
| --- | --- | ---: | --- |
| A | 01, 02, 04 | 358 | 10 comparator self-tests |
| B | 08, 09 | 181 | — |
| C | 03, 05, 06, 07, 10 | 394 | 49 compiled parser tests and actual compiled dependency consumer |
| Total | 01–10 exactly once | 933 | Both original additional scopes |

The normal workflow job, candidate/trusted/laws/nightly and differential
workflow are unchanged. Normal retains the full Mesh/SQL suite, including
private SQL fixtures. Each real conformance worker and both joins keep
the original 40-minute limit. Full GC `conformance-gc-stress` succeeds
only on literal success of all three real GC workers. `conformance`
requires literal success of normal, the full GC join and **all three real
GC worker jobs**; then it obtains the same reviewed public pin and runs
the structural/recording/inventory contract tests against that actual
checkout. Failure, cancellation, skip, missing/unknown or unacquired
results cannot stand in for execution. No changed gate requirements,
waiver, fallback, timeout increase, or sampled execution. The audit's
component arithmetic was a scheduling feasibility estimate, not a
measurement of sharded job wall time or speedup.

### D19 / #39 handoff

The current landed main has no automated D19 caller/workflow; #39 is
held separately. Retain the original required direct and reusable
identities, with the full GC context now an explicit three-worker join.
The receipt validator/coverage inventory for #39 must enumerate and
require the following exact identities, including every real leaf:

| Scope | Direct check identity | Reusable identity under caller `qualify` |
| --- | --- | --- |
| Mandatory full join | `conformance` | `qualify / conformance` |
| Normal real leaf | `conformance-normal` | `qualify / conformance-normal` |
| Full GC join | `conformance-gc-stress` | `qualify / conformance-gc-stress` |
| GC real leaf A | `conformance-gc-stress-a` | `qualify / conformance-gc-stress-a` |
| GC real leaf B | `conformance-gc-stress-b` | `qualify / conformance-gc-stress-b` |
| GC real leaf C | `conformance-gc-stress-c` | `qualify / conformance-gc-stress-c` |

Do not admit a wildcard, omitted leaf, skipped leaf, or aggregate-only
receipt. If/when #39 is separately admitted, update the exact caller
coverage and receipt validation with these identities, retain the exact
head/base inputs and qualify the actual current #39 head/base/synthetic
tree in full, not by transferring existing direct-run receipts. The
dynamic public checkout ref in each real leaf and the top join must be
admitted only for the exact reviewed pin selector after the exact
candidate checkout and subsequent source-identity gate; the old fixed
hex external-ref rule must not be generalized to arbitrary outputs.
This also applies to the unchanged parser differential selector.
Current landed source has no other conformance receipt consumer to
update. This correction does not edit or activate #39, change branch
protection/settings, or assert any actual reusable execution.

### Required qualification and independent review

The local contract tests use the authenticated real public suite tree
and its exact file bytes; recording stand-ins exercise wrapper and
checker command paths without claiming actual compiler/SQL results.
The two joins' complete result truth tables include literal success,
failure, cancellation, skip, empty, unknown and unset. Candidate input,
fixed job identity, checkout/pin/artifact, checksum, runtime-library
and GC environment controls, stage failure propagation, malformed or
incomplete partitions and aggregate control failure are checked.

### Actual local evidence (2026-12-04)

All ten local pinned suite entries (names, modes, blobs and sizes)
matched the authenticated audit's complete public tree listing. Counts
read from those verified original files confirm 358/181/394, total 933.
The final contract run passed all 12 tests, including 17,178 actual
shell guard status combinations (four candidate guards and both joins).
The initial contract test launch exceeded macOS's argv length limit for
the largest generated table; streaming the same table through stdin
fixed only the test-launch boundary. Both logs are retained.

A single actual bounded local native run then executed all three GC
workers in isolated scratch, using the unchanged strict comparer and
original pinned suite files. The copied release compiler and both
runtime libraries matched the independently reported #58 exact-pin
receipt manifest `567febc2c08111eee2f90a95b8b20bf67d44cb05c967a25a11094cf6d1f4afc4`
and its explicit artifact hashes; `meshc --version` reported
`meshc 0.1.13 (git 946f6a0c02c6966c40be03ca0f84cb4d2443444b)`.
Each lane used `MESH_GC_STRESS=1` and that exact native runtime.

- A: 3/3 whole suites, 358/358 vectors, 10 comparator self-tests passed.
- B: 2/2 whole suites, 181/181 vectors passed.
- C: 5/5 whole suites, 394/394 vectors, 7+42 compiled parser tests and
  actual compiled dependency consumer (`parser dependency matched`).
- The strict comparator completion logs match all ten authenticated
  pinned suite identities exactly once, with 933/933 vectors. All
  three exit statuses were zero. The controller observed completion
  at 1336.2s (A), 1665.4s (B), and 1616.6s (C), within its single
  2400s bound. Observed peak owned scratch including system `mktemp`
  directories was 424,095,744 bytes; min observed free disk was over
  161 GiB. No native runtime retry, new fixture, fuzz or external effect.

This was Darwin arm64 native evidence using the authenticated local
compiler and libraries, not the hosted Linux candidate artifact or
an actual Actions checkout/join/receipt. Neither normal SQL nor the
strict hosted differential ran locally. Do not claim measured speedup
from these incomparable timings.

The local receipt is
`~/.local/state/t3-pstack/review-receipts/bind-parser-gc-shards-guard1fd38e40/`.
Key immutable log SHA-256s:

| Receipt file | SHA-256 |
| --- | --- |
| `contract-tests.log` | `a30517dec1787ae0dc363dbde0880c820bab5a11a9f1a1d6f11496e8aa5d1568` |
| `public-inventory.txt` | `ba9217cc170f97f684221d0ae717b87e0b6ab8d4509c90a02ebf75787cca47ef` |
| `vector-inventory-counts.txt` | `a2353ec8bc7c01b2e73064c795da7e9f9be93fe0c8309b41f613d59eccf3dfb6` |
| `native-controller.log` | `e4d168aec2c7bb570c75b90378a4169bd69f0cc8660511805806400ad37dd0ed` |
| `native-a.log` | `6ef908d7d62776a801cc25d88a623af39c805aa2b9c3d24aa0083a75a0bedf26` |
| `native-b.log` | `c345309434cc427d0129cbaf32b73bde0f866fa28891a544584eaa2685b879d6` |
| `native-c.log` | `9af013cbfcf004a2353a7363e74a61e72ad39e02ce8d756b0bc9ef0f9bab79dc` |

### Held hosted acceptance

Fresh independent Sol protected-path review of the exact committed
candidate and outside-candidate receipt/required-check enforcement are
mandatory. Actual hosted direct PR-event qualification must demonstrate
the exact newest accepted pin, base/head/synthetic checkout and candidate
artifact identities on **all** actual acquired real leaves, normal and
differential/laws and other applicable checks, 933 complete GC vectors
across the ten exact suite blobs, ten comparator self-tests, 49 compiled
parser tests, actual dependency consumer, both joins and successful
contract controls. Record actual runner acquisition, results, time and
artifact/checksum evidence; a local pass is not hosted qualification.
Confirm applicable protected checks outside the candidate; do not change
settings or waive any requirements. Keep #81 held until this separate
correction is independently reviewed, actually hosted-qualified and
integrated; only then restack and fully qualify #81 on the actual tuple.
Do not retry either failed #81 tuple. If any actual worker or the
qualification prerequisites cannot pass, stop with the concrete blocker.
