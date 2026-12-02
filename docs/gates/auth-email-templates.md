# T1.5.5 — first email templates

**Status (2026-12-02):** the unpublished candidate stacked on exact D19
#67 passes the full local active and pending law gates and both compiled
and Node snapshot suites. Two scalar laws are verified and independently
replayed; all four original result-law obligations are now classified
as genuine, target-specific V0003 unsupported-model requirements.
The nominal email law binds but is not proved. No push or merge-readiness
claim: #67 must qualify and land, then the feature must pass required
hosted checks and fresh independent review. No email delivery or
auth-flow check is claimed here.

## Recovered artifact

- All nine files from `43039ee40dda5ca333b873b8609d5ea89fa28940` (the
  original T1.5.5 change) are restored as identical Git blob contents:
  the README, manifest, Node verifier, both plain-text emails, both JSON
  fixtures, and both golden snapshots. No copy, slot names or snapshots
  were regenerated.
- `templates/email_template.mpl` recovers the `EmailTemplate` module
  and `templates/tests/email_template.test.mpl` recovers and extends the
  native regression suite from `6459afa605a0cd822415079fd8a4e872e797e668`
  (`lib/magiclink/email_template.mpl` and its tests). The standalone
  `templates/mesh.toml` package (`bind-templates`) has no package
  dependencies. Callers supply source text and an exact
  `Map<String, String>`; no auth, provider, database or network code is
  imported.
- The historical single-pass substitution and ASCII name grammar are
  retained. Missing or extra keys, empty or CR/LF/NUL-containing slot
  values, and malformed delimiters fail closed. Values are never rescanned.
  `email_content` now also rejects trim-empty subjects and bodies,
  without trimming the successfully returned content.
- The native snapshot tests read the actual files and decode the
  **whole** JSON fixture to a map, not just the declared keys. They
  compare both rendered text and the reassembled subject/body with each
  original golden. Each test also rejects an extra entry and each
  missing key on that real fixture; a separate decoder test checks that
  an unknown input key survives JSON decoding.

## Checks run locally

From the repository root, using Node v26.14.0:

```sh
node templates/verify.mjs
node --test templates/tests/reference.test.mjs
```

Both commands exited 0:

```text
PASS email/magic_link (4 slots) -> snapshots/email/magic_link.txt
PASS email/member_invitation (7 slots) -> snapshots/email/member_invitation.txt
PASS contract self-tests (7 groups)
Verified 2 templates against snapshots.
tests 8
pass 8
fail 0
```

The eight additional Node tests check adjacent/repeated/end slots, literal
braces and UTF-8 values, ASCII head/tail boundaries, empty/CR/LF/NUL values,
missing and extra keys, malformed delimiters, malformed and trim-empty
subject/body, preserved subject/body bytes, and both real fixture
snapshots with extra and missing keys. The original verifier also checks
the file inventory, exact declared slot sets, line endings and safe
synthetic fixture values.

A Python static comparison read all nine blob contents directly from
`git ls-tree -r 43039ee templates` / `git cat-file blob` and compared
them byte-for-byte with the checkout: **9/9 identical**. In particular,
the snapshot blob IDs are unchanged:

| Golden | Git blob |
| --- | --- |
| `templates/snapshots/email/magic_link.txt` | `31327c26efe4a9d0297d2e7dcc54e0baf26916ec` |
| `templates/snapshots/email/member_invitation.txt` | `1fe0aa906a15aa5a94c891db9a0fd2910909fdee` |

Python `tomllib` also parsed `templates/mesh.toml` and asserted the
package name, absence of dependencies and exact
`[verify] law_roots = ["laws"]` configuration. The active and pending
law files are in distinct roots. The 17 scoped paths passed static UTF-8,
LF, final-newline and trailing-whitespace checks.

## Historical recorded-pin qualification (2026-12-02)

The published PR #4 head was `65361b189002a4f9a2f6cfa967ed49ee034ca24a`;
its base `aab712f180573ddeb6b3069c210e7307252b2c0d` was already included.
Both record Mesh `f8050490b4c5729505fa6028deaa2dd2607fb789`.
Built the clean submodule using `scripts/build-mesh` (LLVM 21.1, release
compiler and runtime archives) on macOS arm64. The compiler reports
`meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`.

| Check | Result |
| --- | --- |
| `meshc test templates/tests/email_template.test.mpl` | Exit 0, 8/8, both real fixture snapshots and key mutations |
| Node snapshot and reference suites | Exit 0, 2 snapshots, 7 contract groups, 8/8 tests |
| Published head active-law gate, preserving exact main inventory | Exit 0, all four active laws verified including both template scalar laws |
| Published template laws with `--verdict --json` | 2/2 verified, `native_second_checker` |
| Published committed pending-law gate | Exit 1; E0069, `EmailContent` unknown at line 57 |
| Isolated pending contract after separating the nominal law | Inventory exit 0; all three result laws independently report V0003 |
| Committed pending-law gate after separation | Exit 0; one executable file, three target-specific unsupported verdicts |
| Provisional active nominal law after separation | Exit 1; E0069, not a model-unsupported verdict |
| Pending gate self-tests | 24/24 (canonical macOS `TMPDIR=/private/tmp`) |

The three qualified pending laws are `valid_slot_name`,
`valid_slot_value`, and `render_template`. Their reported reason is
"automatic result laws require Mesh Int or Bool parameters and result".
The split retains all four original law declaration bodies byte-for-byte,
both original active scalar laws, the renderer, and its compiled tests.
All nine original template artifacts also remain byte-for-byte identical.

The remaining blocker is not a typo in the Mesh module.
At the recorded pin, `compiler/mesh-parser/src/law.rs` constructs each
expected result function in isolation; `compiler/meshc/src/verify.rs`
uses `mesh_typeck::check(&law.expected)` and treats imports as
actual-function target selectors. It does not populate the expected
function's nominal type environment. A minimal reproduction with only
a public two-field `EmailContent` struct, a public zero-argument
function returning it, and an identically typed law returning the same
literal also fails inventory with E0069. The full result law is preserved
as a provisional active obligation in `templates/laws/email_content.law`.
It cannot be classified as unsupported at this pin, and the active
gate intentionally still fails. Do not substitute a structural surrogate
or change the running renderer to make that gate green.

[Bind M17 #41](https://github.com/snowdamiz/bind/issues/41) tracks the
needed checked nominal context binding and model support. Once qualified
upstream and incorporated into the recorded pin, repair the contextual
binding syntax, inventory and verify the full nominal law, and retain
it as active if verified (or move it to pending only on a genuine
target-specific V0003 model limitation). Repeat the trusted-baseline
preservation, complete pending-law gate, compiled snapshots, conformance
and required hosted checks and obtain fresh independent review. Do not
merge an unclassified obligation or declare T1.5.5 completed.

Raw local receipts (unpublished) are in `.build/pr4-receipts/`, including
`published-active-gate.log`, `published-pending-gate.jsonl`,
`pending-gate.jsonl`, `split-active-gate.log`, and `native-tests.log`.

## Historical D19 #65 candidate requalification (2026-12-02)

The exact D19 candidate Bind #65 commit
`3679671956a07493ab82ca4545d150108cbfc753` records Mesh
`768c8edf54514d732982a986853ab7a8d55eeb86`. Its successful
ClickHouse-replay toolchain job produced the Linux x86_64 compiler and
runtime archives used here. All six SHA256SUMS entries passed before
and after testing. No Mesh source build was repeated. The artifact was
mounted read-only in network-disabled Ubuntu 24.04 amd64 containers on
the arm64 host, with GCC/libc headers for linking the compiled tests.

The local-only candidate includes the preserved unpublished
`7aa2cd910c588ecae12d7e5fe92138357a313eb6` source and the D19 pin.
Main advanced from `aab712f180573ddeb6b3069c210e7307252b2c0d` to
`e1bd8002faab550a0f30a6369fc5478d24973550` (registry slots #43),
still at the old Mesh pin; the new main was incorporated locally for
qualification. The source under test was
`847948eeb91fb8723015d34dcf6aa275b84876af`, before this evidence-only
update. The trusted main inventory was generated from its archived
source with the existing old-pin arm64 compiler, outside the candidate,
as the hosted law gate requires. Independently inventorying the
archived D19 base with the downloaded compiler produced the same
two target identities, access and requirement digests.

| Check | Exact result |
| --- | --- |
| Full template inventory, ordinary verification, and `--verdict` | **FAIL** exit 1, V0101 at the contextual EmailContent import; no complete inventory or verdict |
| Repository active-law gate against trusted actual main | **FAIL** exit 1 at template inventory, after both trusted health and OTLP laws verified with `preserved: true`, no changes |
| Two existing active scalar laws, isolated from the blocking file in a disposable copy | PASS, 2/2, `native_second_checker`, preserved published PR #4 template inventory; both emitted artifacts independently replayed with project match and preservation |
| Committed pending-law gate | PASS, 4 executable files / 14 target-specific V0003 diagnostics (11 registry slots, 3 templates); two README obligations not executable |
| Prior template pending inventory comparison | PASS, all 3 target/access/digest identities unchanged from old-pin receipt |
| Exact upstream contextual authored Int/Bool data proof fixture | PASS, `ContextAuthored.adjust`, `native_second_checker` |
| Compiled Linux x86_64 template tests using exact candidate artifact | PASS, 8/8, including both real fixture snapshots and exact key-set mutations |
| Node reference/snapshot suites | PASS, 2 snapshots, 7 contract groups, 8/8 tests |
| Active and pending gate self-tests | PASS, 19/19 and 24/24 |
| Original artifact and declaration comparison | PASS, 9/9 original blobs, 4/4 original contract law bodies, both scalar laws, Mesh implementation and tests unchanged |
| Track ownership relative to actual old-pin main | **FAIL** as expected for this unpublished test branch: the D19 gitlink adds a second track. Do not publish this branch against unqualified main. |

Mesh #75's actual syntax is `context from EmailTemplate import EmailContent`,
followed by the unchanged actual-function import. The plain import still
produces E0069 on the new pin. With the contextual import, the compiler
instead rejects the real type before inventory:

```text
V0101 Invalid context import `EmailTemplate.EmailContent`:
expected a non-generic data struct with Int, Bool or tuple fields
```

The checker source at that exact pin, in
`compiler/meshc/src/verify.rs` (`check_law_context`,
`context_field_type` and `contextual_signature_type`), restricts
contextual fields to Int, Bool and recursively scalar tuples.
`EmailContent` has two String fields; the real law also needs a String
parameter and a generic Result involving String. Thus the correct
syntax resolves only the import form, not the required binding:
the checker must support the actual String-containing nominal and
Result signature before a proof or a genuine model-unsupported verdict
can be obtained. No surrogate type, rewritten implementation,
weakened law body, gate change, or unearned pending classification
was used.

**Complete template classification:** two scalar laws verified, three
result laws genuine V0003 pending, one nominal result law blocked before
inventory (V0101). No complete active qualification, task completion,
or merge readiness is claimed. The exact-pin compiled tests match all
historical macOS results; no task-scoped snapshot parity discrepancy
was observed. Full parser conformance, full hosted D19 checks, and
independent review are not claimed. Continue M17 #41 for the actual
String/Result contextual binding and model support, then repeat the
full gates. No PR head, target, or GitHub merge was changed.

Raw local receipts are in `.build/pr4-nominal-receipts/`; the external
archived baseline sources, inventories and emitted proof artifacts are
in the directory recorded by `scratch-dir.txt`. The prior author's
branch and original receipts remain untouched.

## Exact D19 #67 stacked qualification (2026-12-02)

This supersedes the previous binding-blocked classification, not the
prior receipts. The preserved source branch at
`35d5e7d5bb5f29b9e87dfa57bb36a4e09cd60e28` is unchanged. The task files
were restacked onto exact D19 #67
`0f908f712fede5210f9e9a60aacfa4cdd0a63156`, whose sole change from actual
main `78ce31802bad97280b537a3c0ca20b655a88e86a` is the inherited Mesh
gitlink `26acb0a048f590ed79d419cdee3caa04f71e621c`. No task commit
changes the gitlink. The restacked pre-classification source was
`25688433dfb1137a3c659ef2de98c69d0a5396e8`; the exact committed classified
source under test was `e460a67c5064ad8b5faf12454335c3264ec91275`,
before this evidence-only update.

The Linux x86_64 hosted source-built artifact from #67's Jobs
qualification run 46838905209 was mounted read-only in the existing
network-disabled amd64 Ubuntu container image. All six SHA256SUMS
entries and the raw artifact SHA-256
`7400ca44dbb69f1a43818fc92adb8b60a43a135a948f483be5f8dc435bc9d973`
matched before and after testing. The compiler reported precisely
`meshc 0.1.13 (git 26acb0a048f590ed79d419cdee3caa04f71e621c)`.
The runtime archives came from the same artifact. No Mesh toolchain
build was repeated.

### Actual nominal requirement classification

With the complete actual nominal law still provisionally active, the
exact compiler independently returned inventory exit 0, ordinary
verification exit 1, and independent verdict exit 1. Both verification
runs verified the two scalar laws and returned this one diagnostic:

```text
V0003 law-unsupported
Law for `bind-templates::EmailTemplate.email_content/1 (String) -> Result<EmailContent, String>` did not verify:
contextual proof model does not support checked signature type `String`
```

The law inventory binds the public implementation in
`email_template.mpl` with arity 1, exact signature
`(String) -> Result<EmailContent, String>`, and requirement digest
`7ee0c8d0acb6d6b149ec74d44e0ab7bdfcfaab2bceb58fc38fcdeeea7499db73`.
The ordinary and independent verdicts are both `unverified` and
contain no assurance or proof. The diagnostic's primary span matches
the actual law; neither run reports a binding failure or open proof.
Mesh #78's semantic admission enables this binding, not a String/Result
proof.

Under unchanged AGENTS section 8, this never-verified law belongs in
executable `templates/laws-pending/email_content.law`. Only the file
location and explanatory comment changed. The post-move inventory,
ordinary pending gate and isolated independent verdict retain the
same target, access and digest and the exact V0003 reason. The other
three pending law identities and both active scalar law identities
are unchanged. No existing verified requirement was moved or weakened.

### Local qualification

| Check | Exact result |
| --- | --- |
| Full pre-move template inventory | PASS — exit 0, three exact targets |
| Full pre-move ordinary and independent verdict | Expected exit 1 in both: two verified scalars, one genuine V0003 for actual nominal target |
| Isolated post-move nominal inventory and independent verdict | Exit 0 inventory; exit 1 V0003, same target/access/digest |
| Complete repository active-law gate against exact trusted #67 inventory | PASS — exit 0, 56 verified, all 54 trusted requirements preserved with zero changes |
| Actual old-main vs candidate compiler inventory | PASS — all seven package inventory objects exactly equal, 54 requirements; local supplement, not the mandatory hosted D19 gate |
| Final active template inventory, ordinary and independent verdict | PASS — 2/2; published template baseline preserved, zero changes |
| Final active template emitted proof replay | PASS — 2/2 project-matched, independent verdict, preserved published baseline |
| Complete committed pending gate | PASS — exit 0, 11 executable files, 26 target-specific V0003 diagnostics, including all four template requirements |
| Compiled Mesh template regression/snapshot tests | PASS — 8/8, both real snapshots and exact key mutation tests |
| Node snapshot and regression suites | PASS — two snapshots, seven contract groups, 8/8 |
| Active and pending gate self-tests | PASS — 19/19 and 24/24 |
| Original artifacts and source comparison | PASS — 9/9 original public blobs, 4/4 original contract declaration bodies, both scalar declarations, implementation, tests and manifest unchanged |
| Track ownership against exact stacked base | PASS — templates track only, no shared label or task-owned gitlink |

The trusted active baseline was generated outside the candidate from
an archive of exact #67, using the exact new-pin compiler and unchanged
base gate. The existing downloaded old-pin compiler
`284e8485a86bb2f172521bd54f7b6b5b37135090` independently inventories an
archive of actual old-pin main; all six checksums passed. Its seven
package JSON inventory objects are exactly equal to the trusted #67
inventory. The candidate gate preserved those 54 requirements as well
as verifying the two new active template laws. Independent template
replay additionally preserved the previously published template
inventory. Hosted D19 old-vs-new-pin preservation remains mandatory.

The exact classification is now **two verified active scalar laws,
four genuine V0003 executable pending result laws**, with the M17 #41
remaining proof-model gap. There is no task-scoped snapshot parity
discrepancy. Full parser conformance and other hosted qualification
remain outside this local requalification. Raw receipts are retained
in `.build/pr4-26acb0a0-receipts/`, with the trusted archives, inventories
and emitted proof artifacts in the external directory recorded by
`scratch-dir.txt`. The prior branch and receipts remain intact. No
push, retarget, GitHub merge, or new PR was performed.

## Deferred to T1.5.2

The recovered magic-link fixture and golden use the synthetic
`https://app.bind.example/login/magic?token=...` URL. The historical
`6459afa:lib/magiclink/magic_link.mpl` constructs
`#{config.app_origin}/login/confirm?token=...` instead. Choosing and
exercising the actual sign-in route, provider delivery, browser binding,
one-use behavior and expiry belongs to **T1.5.2**, not this template
recovery. T1.5.5 treats the URL as an opaque caller-supplied slot value
and preserves the existing fixture/copy; invitation delivery is likewise
outside this check.
