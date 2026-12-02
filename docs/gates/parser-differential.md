# T2.1.6 parser differential qualification

## December 2, 2026 — R1 arithmetic/epoch source-kind correction, execution hold

**Decision: source-only candidate; SQL qualification not run.** Fresh
independent R1 review of `0805ff1e9771f6c47721debf060da546c3426852`
found six missed explicit numeric JSON scalar consumers. The prior
branch and all receipts are preserved. This isolated branch,
`t3/pr47-json-numeric-arithmetic-r2`, inherits landed main
`48fc8f8ed346a6513c0cbd51c603dcc1a44f69f8`, whose tree is identical to
the previously qualified #67 candidate. The exact recorded Mesh pin
remains `26acb0a048f590ed79d419cdee3caa04f71e621c`. Source commit
`862cb3d5bed2196f6e0d952bbd3e38970062fe4a`; no task-owned gitlink,
schema, or pending-law changes.

### Complete scoped source-kind boundary audit

The same `bps_json_number_value` that already guards typed int/float/bool
conversions accepts a complete JSON numeric scalar without decoding it
through binary64. R1 identified two additional arithmetic operations and
all four explicit Unix formats that bypassed this boundary. The prior
helper calls accepted raw numeric, text, int or float tags, not an
intermediate JSON numeric tag. This is a source-inspected explanation
of the R1 finding, not a newly executed old SQL reproduction.

| Consumer | Corrected boundary |
| --- | --- |
| Typed int/float/final conversions and bool | Existing guarded conversion retained |
| Scale multiply/divide | Retag exact JSON number before the existing binary64 conversion, in both ordinary and special int-hole paths |
| Unit identity, multiply/divide, reduced cross-base ratio | Retag before the existing binary64 conversion |
| Explicit unix_s | Retag before existing exact decimal seconds-to-ms truncation |
| Explicit unix_ms/us/ns | Retag before existing exact integral and signed Int64 checks; divide only after success |
| Implicit timestamp | Existing tag guard unchanged; no #45 policy expansion |
| Explicit JSON stringify, calendar time, lower, enum, hash, mask, drop | Existing source-kind behavior unchanged |

Nonnumeric JSON never becomes a typed number. Existing explicit
structured decimal-string paths and implicit string rejection remain
unchanged. Arithmetic still consumes the existing binary64 representation;
epoch conversion retains the original numeric token. No scale factor,
timestamp result domain, or wider #45 acceptance rule changed.

The 73 new private native SQL fixture definitions and isolated standalone
probes cover ordinary arithmetic/epoch successes for object/args/text,
multiply/divide and unit ratios, signed zero, fractions that round in
binary64, exact fractional seconds, safe timestamp boundaries, signed
Int64 endpoints for ns (safe result), signed overflow before division,
JSON bool/string/null/container refusals and ordinary typed-text controls.
The leading int-hole cast/scale path is separately exercised. All
timestamp success expectations are in the existing shared safe result
domain; no out-of-domain positive result is asserted. No public golden
was added.

| Check | Result |
| --- | --- |
| New standalone probe schema and independent reference (including embedded tests) | **73/73** |
| Exact packed merged-public TS runner, strict against probe expectations | **73/73**, zero diagnostic-code differences |
| Python differential / SQL option harness tests | 24/24 / 3/3 |
| Track ownership | pass with required `shared` |
| New compiled SQL fixture execution / old SQL reproduction | **NOT RUN** |
| New Mesh/SQL/TS strict HTTP probes, 777, 41 + 16 + 59, seeded controls | **NOT RUN on this source** |

Only small local source/reference/packed-TS checks ran. The founder
ordered a workload hold after free disk dropped below 12 GiB (observed
about 9.2 GiB). No new container, server, compiler build, or large
execution occurred after that instruction; no resources were deleted.
The existing #67 executable receipts below remain evidence for their
own source only. The two M17 pending obligations are untouched.

Required before qualification: actual retained SQL failure replay and
fresh compiled SQL fixture, strict HTTP probes/complete corpus and
negative controls when capacity permits, fresh independent R2 review;
full GC-stress/nightly and unresolved M17 binder support remain mandatory.
No push, retarget, merge or waiver.

Raw source audit, generated isolated suite, reference and packed-TS
comparison receipts: `.build/pr47-json-numeric-arithmetic-r2-receipts/`.
The initial probe generator schema/embedded expectation errors are
preserved; only fixture metadata/sample corrections were made before
the final schema/reference pass.

| Raw report | SHA-256 |
| --- | --- |
| `numeric-arithmetic-probes.json` | `7cd90edb06ecedd98a9de222550b30d4951658797f15b73d0408bb51ac23429a` |
| `generate-probes.py` | `c1286dea298ea57816e81bc4818b6ae81aa7d783a2fa3a113ad0cc60d642bc6f` |
| `validate-reference.mjs` | `c02ef41cad964d4595148aa6edcce3e9280a58afb28a00171765a41e3adbcafd` |
| `reference-validation.log` | `820f8fe4d2ef678827c86053bc457b52af1fc99eea041e4651576bb4493f0750` |
| `packed-ts-strict-report.json` | `fa15f2fffc78508a4dcd59ccead24bf92ca388ae3b6025c2273b9f35a48590f6` |
| `source-audit.log` | `9dc432cc86574943d6a6be38708f0e543625fd91b73c5407fc12c5f725325284` |
| `harness-unit.log` | `bfffb1d40679de2506a9846159e550bba2373c83cd4c1c81e017c22976bc2d2b` |
| `sql-options.log` | `199ba496f288116d36c62f29346d4fbf0bd75745a1c893abfcbdaa4c6d5b1033` |

## December 2, 2026 — Exact #67 D19 candidate, Mesh 26acb0a0

**Decision: hold for two pending-law inventory failures, nightly qualification
and fresh independent protected-path review.** This is unpublished local
work against the qualifying #67 candidate, not a retarget or merge claim.
The prior source-kind branch `29c69f6887df66d9cc8b72ad30bcf4aad09ac6b4`
is preserved.

- Branch: `t3/pr47-source-kind-d19-26acb0`; exact #67 base
  `0f908f712fede5210f9e9a60aacfa4cdd0a63156` and inherited gitlink
  `26acb0a048f590ed79d419cdee3caa04f71e621c`. The initial merged source
  was `38674734e2b4ee097bf79c68b59a4852c780034e`; the law-only delta and
  tested differential source are
  `3bba0873ea8ec66867e1a8289f048a28423ab970`.
  No task-owned gitlink, schema or parser implementation change.
- Hosted source-built Linux amd64 toolchain artifact ID `15583888519`,
  verified raw SHA-256
  `7400ca44dbb69f1a43818fc92adb8b60a43a135a948f483be5f8dc435bc9d973`;
  all six inner checks pass, and the executable reports that exact pin.
  Read-only artifact mount; no compiler rebuild. Fresh small Mesh/SQL
  runners are byte-identical to the source-kind qualification below.
- Exact merged Bind-OSS #9
  `f8d3365e17a8e351a13a3b29a2a47741c43fe463`, tree
  `f16f675104b2f212163bebf2d2aff2d4d11f639e`, identical to reviewed R4.
  The 66 installed package files exactly match the verified packed runner.
  777 goldens and all standalone retained probes are unchanged.

### Actual compiled and HTTP qualification

One disposable loopback ClickHouse 26.3.72.6 (cached image digest
`sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`)
was used with 2.5 GiB memory, two CPUs, bounded tmpfs, read-only queries,
one SQL worker and a no-network native runner. The disk watchdog required
at least 10 GiB before a lane and stopped at below 8 GiB; it did not trip.
All owned containers stopped and were removed after retaining evidence.
No new image, live store, or other container/volume was removed.

| Check | Result |
| --- | --- |
| Original parser compiled tests, normal / GC stress | **42/42 each** |
| Source-kind compiled parser tests, normal / GC stress | **4/4 each** |
| Compiled matcher | 18/18 |
| Strict public goldens, actual HTTP | **777/777** (749 evaluated, 28 refusals) |
| Strict retained witnesses | **41/41** evaluated |
| Strict numeric-chain probes | **16/16** evaluated |
| Strict source-kind probes | **59/59** (58 evaluated, 1 refusal) |
| Historical seeds v1/v2/v3 | **200/200, 100/100, 200/200** |
| Seeded controls | **4/4 caught and replayed**, clean 777-vector baseline |
| Current seed, 600-second budget | **3,300/3,300**, 2,859 evaluated, 441 refusals, 607.231 seconds |
| Trusted active law inventory/preservation vs exact #67 base | **54/54**, all preserved |
| Differential / SQL option / law gate / pending gate unit tests | 24/24, 3/3, 19/19, 24/24 |
| Track ownership and self-tests | pass with required `shared`; 33/33 |
| Pending law gate | **FAIL**, 10 qualified unsupported, 2 inventory failures |

Every strict differential result had zero disagreements and zero diagnostic
code differences. In the timed lane, 1,621 clean constructed cases checked
4,137 expected fields; the existing oracle exclusions were 70 literal
collisions, 40 structured numeric JSON and 5 timestamp-domain fields.
These remain under strict pairwise comparison. No #45 expansion or waiver.

Exact seeded controls (all injected, caught, identically replayed):

| Control | Case | Observed difference |
| --- | --- | --- |
| `ts:float_scale_ulp` | `vec_hole_int_to_float_field_016` | qty binary64 `c05f400000000000` vs `c05f400000000001` |
| `mesh:int64_precision_loss` | `vec_hole_word_before_comma_id_lit_019` | id 43 vs 42 |
| `sql:status_drop_to_missing` | `vec_tr_int_hole_overflow_string_drop_020` | n dropped vs missing |
| `sql:sql_unexpected_refusal` | `vec_hole_word_basic_001` | unexpected compile refusal on supported spec |

### Pending-law qualification and negative binding controls

The #77 native loop regression is resolved by the inherited pin. #78
improves semantic admission, but the original gate still failed
E0069/E0004/E0069 for the three parser files.

- `number_end`: A context-only import reached E0004 on `slice`. The
  actual corrected obligation explicitly binds checked `ScanInput` and
  inlines the **same** Bytes.slice/Bytes.to_utf8 operation formerly
  supplied by the helper. The independent longest-prefix enumeration,
  grammar and bounds are preserved. Inventory succeeds. Native
  verification returns V0003 for checked field `ScanInput.bytes :
  List<Int>`; the actual pending gate qualifies it unsupported, not
  verified. No active law is demoted.
- `seconds_milliseconds`: **inventory FAIL E0004**, undefined private
  helper `decimal_integer`. The original normalization and arithmetic
  reference is retained; helper import binding is still absent.
- `unix_integer`: **inventory FAIL V0101** after the genuine context
  import, checked `FieldValue.FloatValue.0 : Float` is inadmissible.
  The full original integer-conversion obligation is retained.

The latter two are genuine failures, not unsupported verifier verdicts.
The full pending gate remains red. Both failure traces and the context-only
negative control remain in raw evidence; nothing is filtered or waived.

Remaining: the two binder capabilities, the mandatory 3,600-second nightly
and full GC-stress vector/consumer conformance (the compiled parser test
stress lane above passed), full hosted required gates and fresh independent
review after #67 lands. The complete standalone private SQL fixture pass
was not rerun in this HTTP lane. No push, remote polling, retargeting,
new gitlink or golden additions. The stopped historical `bind47-d19-*`
containers were not created by this qualification (the old runner mounts
a different worktree); they were preserved rather than deleting another
owner's disposable state.

Raw evidence: `.build/pr47-source-kind-d19-26acb0-receipts/`. This
documentation commit changes only receipts/obligation notes.

| Raw report | SHA-256 |
| --- | --- |
| `parser-normal.log` | `f2e171321a515f5f3ab76387517ddc8012bedaeecbba588cd4cf307f65795bb1` |
| `parser-stress.log` | `19f92f956a1b4cc9d66d911033b03f1bdc6d47de779db87e88a56ba040610923` |
| `matcher-normal.log` | `1a30c8e91e85564eecd7ef009e4f816c97c06e6aa32702540dc9dbeea4a37f65` |
| `pending-before.jsonl` | `51328465919b0fa912c78adcc0b15f48bf78a42916f16419136e9d89edb34b42` |
| `pending-after.jsonl` | `cc70ef1cc8418541efc8f902d9a6257a801cacc0063623a8b56311ece7d880a4` |
| `number-context-list.stderr` | `7afd14c32a73959a6c364809c28d432a60e88e8f1887693b970f6bef29931c9b` |
| `number-inline-list.stdout` | `90b2cebfda5eaac8102ba9a2efea80820b01b2f5bed5b90178b7b493b594a62c` |
| `number-inline-verify.stdout` | `2f4af8475ed98632f1c72b7e49628a6c7582a8d809ea892a97b5754236e24ecd` |
| `unix-context-list.stderr` | `7836e76352200cc4ffab013fd9b8b4b98ddf205a08ee48f1ac1bf10cc0ba41aa` |
| `active-laws.log` | `9d402c575c2f8f50231032600010889bdd18fc3f1056373ede8a2221fb626f7b` |
| `goldens/report.json` | `7ff2a2df84cbf8e6906224a5cf727c71cae004d0fdb6d1b42fe82f76fc8ba43a` |
| `retained41/report.json` | `f83e59815aeeb09fd6e0d2cc2f86a64a6cfe7c5a9baae6c0fd185bd25960e586` |
| `prior16/report.json` | `8bbf2557316fd7e3b5c1cd49ce94bc9ffa9ef7cd387645b9db4a044cac80ae7e` |
| `source_kind59/report.json` | `9078dac8cc3958497576fc134b51d9139726dc563e696f9ca1866fcf4d8407d4` |
| `self_check/report.json` | `b434c8d50554e6cda1850adf79288099daad4a830013815f13187a3c78154a45` |
| `bind-t216-v1/report.json` | `74c25828f945270cf1abf77102ee7852d712d74915ae6b42f275fb58d8d4936b` |
| `bind-t216-v2/report.json` | `c172052be3d7d9dc5986643afec30e4ba744d0b5bc5dfcdd848798739e9dd58d` |
| `bind-t216-v3/report.json` | `df3c60ff1694b3f707377d31315d6c12c678677a50f79c926c21a500f6f009d2` |
| `current_600s/report.json` | `20cc438b14e82b5dc093c4781e2540954dd0d321c04f8a2168c3e515235581de` |
| `build-runners.log` | `6ce41ed23b630f15001516103ae70af44c54db86080956948f51303420160992` |
| `toolchain-verification.log` | `df4eedbb5aac8f2db79e5a1a421bebf32bc5dac5993700a196ce38a8770855b3` |
| `public-tree-identity.log` | `579d09121d9a2bb4da73d6ea7b7c2088f002d37ec632433f5f579c2ca32314ce` |
| `resource-monitor.log` | `d0d9f8b56461efe09868ad3c16046b8b33c7e95373c99c92fad7953fa7b37187` |

## December 2, 2026 — Explicit JSON source-kind serialization and merged public source

**Decision: hold for D19 and full server qualification.** Isolated local
branch `t3/pr47-json-source-kind-candidate`, tested source
`e9f39506278a2d21fd0ad51e7aae27610fd6c728`; the prior qualified branch
`116944d74d991a96178b92c0ea6fbcc43eebb2ef` and receipts remain intact.
The recorded Mesh pin is still `284e8485a86bb2f172521bd54f7b6b5b37135090`.
No gitlink or schema change. Upstream #77 and #78 have landed at
`26acb0a048f590ed79d419cdee3caa04f71e621c`; their Bind D19 qualification
is being coordinated separately.

Bind-OSS #9 landed at `f8d3365e17a8e351a13a3b29a2a47741c43fe463`.
The local Git object confirms its tree
`f16f675104b2f212163bebf2d2aff2d4d11f639e` matches independently reviewed
`4745c566fa6e4c61edb6f1658943f601a6762454`. Both reusable parser workflows
now check out the merged revision and verify the corpus tree; the
differential workflow also checks the runtime tree, packs the runtime
from that source, and records the merged revision as the default
provenance. Strict diagnostic checks, all original statuses/refusal
checks, timed budgets, seeded controls, law gates, stress checks and
required outcome/artifact checks remain in place. The seeded baseline
now explicitly requests strict diagnostic codes too. Historical replay
can still supply its original provenance.

### Correction and scope

The 59 independent source-kind probes are preserved outside the shared
golden corpus. The earlier exact-pin Mesh run passed 22/59: 37 explicit
JSON stringify outcomes failed, and structured JSON calendar/IP transforms
had incorrect diagnostics. The original input, output, suite and report
are copied into the receipt directory without alteration.

Mesh explicit string conversion now uses the existing exact JSON encoder
for nonnumeric JSON values and preserves the prior numeric-token path.
SQL re-encodes decoded string/key tokens individually, compacts token
separators and leaves numeric tokens intact. It does not deserialize a
numeric-containing container via a binary64 JSON representation. Actual
escape tokens are normalized (including slash, control hex case and
Unicode line/paragraph separators); literal backslash-plus-u text remains
literal. Non-JSON values are not tokenized for stringify, and non-string
tokens are not decoded by the new string quoting path.

Explicit JSON-source calendar and IP failures now return `invalid_time`
and `invalid_ip` respectively, with existing typed/non-JSON diagnostic
paths and implicit string/timestamp behavior unchanged. Existing numeric
casts, exact nested number tokens, source-kind checks, raw/decoded
inner-marker checks, and duplicate-member privacy handling remain.
No new general numeric spelling, duplicate-member ordering, hash,
scale or timestamp-domain policy is chosen.

### Bounded local qualification

The existing checksum-verified Linux amd64 `284e8485` toolchain built
only the small changed programs and the focused standalone Mesh test.
Mesh CLI SHA-256
`f6e7cb0c03e23eca476a3b4b7aa6b94f2ac1428c1658b3bd274767e9388f0987`;
final SQL fixture SHA-256
`cecabf11bb028dd59067d1e84195e285b1cff0c49722d82f943c66b58c6c9887`.
The installed packed public runner remains byte-identical to all 66
files in the verified R4 artifact (tar SHA-256
`30c506958fe34ea1d1b9541adf9effd54c9529aef5bbd0d45cf6374b3890e914`).

No ClickHouse server was launched. For focused SQL execution only, a
receipt-local adapter exercised the unchanged generated SELECT and
strict result decoding/comparer through the matching, cached ClickHouse
26.3.72.6 **local** executable, one capped no-network process per query.
Raw SQL, stdout and stderr are retained. This is actual SQL execution,
not the normal loopback HTTP differential gate.

| Check | Result |
| --- | --- |
| Independent source-kind probes, previous Mesh | 22/59 |
| Independent source-kind probes, corrected Mesh / packed TS / expected | **59/59** |
| Independent source-kind probes, real ClickHouse local + Mesh + TS | **59/59** (58 evaluated, 1 documented refusal) |
| Prior numeric-chain probes, same three local executables | **16/16** |
| Six original string-chain goldens, same three local executables | **6/6** |
| Complete 777 shared corpus, Mesh + packed TS + expected (SQL not run) | **777/777** |
| Retained previous disagreement cases, Mesh + packed TS + expected (SQL not run) | **41/41** |
| Focused private SQL fixtures: exact numeric spellings, JSON types, escaping, nested numbers, privacy, typed controls | **36/36** |
| Canonical string and container controls, slash-escape setting disabled | **3/3** |
| Focused compiled Mesh test file | 4/4 |
| Differential harness / SQL fixture option unit tests | 24/24 / 3/3 |
| Ownership gate and tests | pass with required `shared`; 33/33 |
| Workflow YAML syntax and local exact public tree verification | pass |

Every completed strict comparison had zero disagreements and zero
diagnostic-code differences. No shared vectors were added. Full
loopback-server SQL goldens and retained cases, the complete private
SQL fixture set, timed PR/nightly, GC stress, compiled/law checks on the
new D19 pin, and fresh independent protected-path review remain required.
The disk fell back to approximately 14 GiB with high swap; no full
compiler rebuild, new Docker image, or server test was attempted.
All bounded test processes ended; no push, hosted check polling or PR
mutation.

Raw evidence: `.build/pr47-json-source-kind-receipts/`. This documentation
commit records results from the exact source and executable identities
above.

| Raw report | SHA-256 |
| --- | --- |
| `before-report.json` | `6f100184ba26aec3c0915421c15585d0c279ff63430528b2f638d291b127aa03` |
| `after-mesh-report.json` | `7cccb521bcc3becb02633f0729eea1bef0563715b0b716067d1bf5b860b8880b` |
| `source-kind-local-strict.json` | `88b3f720ce64a91a047d09c19bd73a766388944b70e595df2dd93ffa9fd97743` |
| `prior-16-local-strict.json` | `e57c2bb2fd82de0b7799692118db14d05650d8fed9933cdf60574552d68890fa` |
| `six-goldens-local-strict.json` | `bbd902332ef32ec82e709d869926ae8acf5c11320f983b62fb78c13d2c19177b` |
| `goldens-mesh-ts.json` | `28a732c1fb69792b778cc638dc71a37a0fe562b9ff9c4ee2959103166bb64902` |
| `retained-mesh-ts.json` | `d9f2e38532c5c1e120858fcc2a093eb353c4729d7819c18cff096853109588fc` |
| `prior-16-mesh-ts.json` | `24dca40ef7bdbb352f1c83f026f5fa9328ab7143f735ceef54c91862225b0d40` |
| `source-kind-mesh-ts.json` | `39beb652707c8c4510806369497fa8d374ac1a466fa0400db87fda2b40329477` |
| `private-local-report.json` | `0969a9c12aca7a9a5cff2eec87d230af88721ca68e809c567bc2fe476aeabb56` |
| `private-local-slash-off-report.json` | `a24817c1181a93c7bed74784cbc11376e3e8bf2354bf6d34f15cca92051129b4` |
| `build-focused.log` | `0659044e97bcd8a2beaedab540bc5ddb93bb92267b2ac4859d56e82af45a8c44` |
| `sql-final-build.log` | `92e66b3b21ad800394838adffff63183850115028043a96d6bdbb2c26b6c98b3` |
| `harness-unit.log` | `1808f3d4bcce3929e6bf2802c560366514f1b7a508751a6c9d162b4aa8465b34` |
| `sql-options.log` | `0d7c31d786159257a7e18ebd360e600999a69509df5d618d74c2bc6c275fe249` |
| `public-tree-identity.log` | `a2adc1606485cb8a0c002a44d4327109802dfcdcd6524e4f77cb0a62b3290a65` |

## December 2, 2026 — Retest on the newly landed D19 bump #66

**Decision: hold.** The shared local main tracking ref advanced during the
qualification below to `57a29987b7f7c0fbeffe8a441c89d424316bdf81`, with the
landed Mesh pin `284e8485a86bb2f172521bd54f7b6b5b37135090`. Its only
tree change from the previously tested main is the gitlink.

The two independently identified prior candidates remain unchanged.
The numeric-chain follow-up was merged with that landed main on a third
local branch, `t3/pr47-sql-json-numeric-chain-main-284e`, tested source
`1fb6e7d04105dacfe80e190a214065455ddec455`. The branch has no task-owned
gitlink or schema diff against main. All parser, oracle and comparator
sources are unchanged from the follow-up below.

The already-built, checksum-verified `284e8485` compiler and runtime
archives produced both fresh Linux amd64 opt-level 0 runners; no
toolchain rebuild. SQL executable SHA-256 is byte-identical to that in
the earlier follow-up
(`9166e389199d32c7f46f2ce7af7bc67cc0b84e58e429e05dd790c7ac6e4aeaca`).
New parser executable SHA-256:
`97234f08397fddf9676438ae548dbbc4763da0b7e2f8f855d5a5408c66c66c45`.
The same exact unpublished packed R3 CLI and unchanged public corpus,
retained cases and isolated probes ran with strict diagnostic codes on a
fresh, memory-capped, loopback disposable ClickHouse 26.3.72.6 and
no-network runner.

| Check | Result |
| --- | --- |
| Strict R3 goldens | **777/777**, 749 evaluated, 28 documented refusals |
| Strict retained 41 | **41/41**, all evaluated |
| Strict isolated R3 probes | **16/16**, all evaluated |
| Trusted active laws on actual main and candidate | 26/26, all preserved |
| Matcher | 18/18 |
| Parser native regression | **FAIL**: T0101 SIGSEGV after 23 named passes (#77) |
| Pending law gate | **FAIL**: parser inventories E0069 / E0004 / E0069 (#78); seven other files qualified unsupported |

All three strict differential reruns have zero disagreements and zero
diagnostic-code differences. The private controls passed on the preceding
same SQL executable; the 600-second lane and seeded controls below were
run on the original string-only candidate, not newly on this head. No
new timed or GC-stress/nightly run was attempted on 284e8485: disk free
fell to approximately 12 GiB and swap remained high. All owned disposable
containers stopped and removed; no OOM in the final ClickHouse fixture.

Remaining: upstream #77/#78 fixes and exact-pin requalification, published
Bind-OSS R3 artifact after independent review, current full PR and
nightly differential lanes and GC stress, independent Sol review and
required hosted checks. No golden probes were published, no pin rollback,
no gate exception, and no #45 policy or unrelated diagnostic change.

Raw evidence: `.build/pr47-sql-json-main-284e-receipts/`.

| Raw report | SHA-256 |
| --- | --- |
| `probes/report.json` | `7e62b4908a1cbbbe55d63665b8796e51c490b9559326df6d50f7afeae5aec522` |
| `retained41/report.json` | `b413f7c917c6c96748ac6b9c736f58bef6e13b94a9d4fb7ac9f83c217bab582e` |
| `goldens/report.json` | `2825410d543a6625710a6eefb9071a694773d3c2e3d68cb8b247044a8d33a2e2` |
| `active-laws.log` | `91344e2efd6c08ec929e6abe7dd68f948e373e044c2d78a6b72cd334614d5d34` |
| `pending-laws.jsonl` | `6e4f99b7bc3aa087d8c38f958a4d97c080f60528cf05ee95b7f78566b8545f07` |
| `matcher-pin.log` | `92844ea1a197e40a7ad92d725ee524f00226f767310d8f1df6baa4a24a2d8c6e` |
| `parser-pin.log` | `c8717375eade8a90a0c771ccafa7518d01dc81910939ba0082ef9895ea7a8271` |
| `build-runners.log` | `ea04742a6bd764221248092ca5596f81ea7ef95c886af0d616c6f797f6688bc6` |

## December 2, 2026 — R3 isolated JSON numeric conversion probes

**Decision: hold for upstream and full qualification.** This follow-up is
separate from the string-only candidate `ceb6cc6125c8f68b730e9286036f925e6ae5fd19`
below. Tested source: `c6d58eb184804063d398c9719ac8a0fbb6f9f988` on
`t3/pr47-sql-json-numeric-chain-candidate`, same main and Mesh pin as below.
Bind-OSS R3 source and packed CLI:
`83df55226b8c3589ffabe36d099c7cafc9d3b913`; verified 66/66 installed files
against the packed archive. The 777 shared goldens and 41 retained cases
were not changed. The 16 probes remain standalone reviewer evidence,
not shared goldens.

The string-only compiler still failed all 16 isolated probes. Comparison
against the live Mesh outputs identifies 74 differing SQL fields:

| Route | Unique SQL field differences |
| --- | ---: |
| JSON → explicit Int64 | 10 valid rejected, 4 overflow codes wrong |
| JSON → implicit Int64 | 10 valid rejected, 4 overflow codes wrong |
| JSON → Int64 → string | 10 valid rejected, 4 overflow codes wrong |
| JSON → Int64 → drop | 10 valid rejected, 4 overflow codes wrong |
| JSON → explicit Float64 | 16 valid rejected |
| JSON → explicit bool | 2 valid zero values rejected |

The 16 overflow-code differences are counted three times by the strict
Mesh/TS/expected comparisons (48 in the report). Exact fractions still
reject int/bool; no changes to the diagnostic mapping are necessary.

The string fix's complete JSON numeric token extractor now feeds a
numeric-tagged value only into explicit/implicit int, float and bool
conversion, and explicit string casts. The existing exact-decimal Int64
bounds/integrality, binary64 conversion and exact zero/one bool logic
perform the conversions. Non-numeric JSON is never retagged; implicit
string finalization, hash, scale/unit and timestamp paths and their
diagnostics are unchanged. No schema, gitlink or #45 policy change.

| Check | Result |
| --- | --- |
| 16 R3 isolated numeric probes, pre-fix | 0/16, 48 diagnostic-code differences |
| 16 probes, post-fix (live Mesh, packed R3, SQL, expected) | **16/16**, zero disagreements/codes |
| Additional private object/args controls | 10/26 pre-fix; 26/26 corrected SQL; 26/26 retained Mesh |
| All private SQL fixtures including string correction | 201/201 (199 evaluated, 2 documented refusals) |
| Strict R3 full corpus | **777/777** (749 evaluated, 28 documented refusals), zero disagreements/codes |
| Strict retained disagreement cases | **41/41** all evaluated, zero disagreements/codes |
| Harness / fixture option unit tests | 24/24 and 3/3 |

The new fixture was compiled using the same verified pin, not another
toolchain build (SQL executable SHA-256
`9166e389199d32c7f46f2ce7af7bc67cc0b84e58e429e05dd790c7ac6e4aeaca`).
The original 600-second run below is the string-only R2 qualification,
not a new timed run for the R3 follow-up. R3's separate observations about
JSON→hash, numeric IP-mask diagnostic, and explicit/implicit timestamp
domain disagreement remain open and outside these 16 probes; scale/unit
routes were not changed. #77/#78, full GC stress, nightly, independent
review and hosted checks remain required.

Raw evidence: `.build/pr47-sql-json-numeric-chain-receipts/`. The original
string-only candidate and receipts are preserved.

| Raw report | SHA-256 |
| --- | --- |
| `probes-before/report.json` | `b12d65069cf274a280f02554e8feebef54eb559a07a3fd9d7df2d4db2137f1fd` |
| `probes-after/report.json` | `64664fc07130d764c4b5143fd945c5309060edb85d9e19279a948bba19e21cfa` |
| `goldens/report.json` | `3222f3eeee3a1a4f81df33769df292a9c690561d0f795424be72f55e2bcb2c4f` |
| `retained41/report.json` | `30a6c25b180cfe0d07ad25e08122b825bf6c8cf76566f9b593f618fb2da3f638` |
| `private-fixtures-red.log` | `2653c6374cea2dd9950791aab87bf87f9dc83650d858581dc7eec3059944b500` |
| `private-fixtures-green.log` | `22482ca0779ee93513807e4119cd880dc1024cced3ac26793eb549e4a41331f6` |
| `private-fixtures-all.log` | `d8085fe1cf7e2900700826f73874df9da1ef206577211f3d1bec0d579a9db6ea` |
| `private-mesh-fixtures.log` | `c4495219de6131eb1112b845b27460083332b438ad1c9e522314039338dc8003` |
| `numeric-chain-probes.json` | `fdc66ed8b81c1704853aae3ecea025be236d72c44553756c6a4a86b5429b4a0a` |

## December 2, 2026 — Landed main and exact numeric JSON string casts

**Decision: hold for upstream and independent qualification.** The six new
SQL-only failures in the unpublished Bind-OSS exact-number candidate are
fixed locally; the 600-second differential lane is clean. This is not a
published PR, a #45 policy decision, or complete T2.1.6 qualification.

- Tested Bind source: `5e8eefa460b485a110f32a6ef7a3311fc7e3481f`, on
  `t3/pr47-sql-json-string-candidate`. Landed main
  `7afa32d286d41b74163bf958d8f0d82883bd74e3` was integrated, including #65.
- Mesh is the unchanged landed gitlink
  `768c8edf54514d732982a986853ab7a8d55eeb86`. The SQL fixture was freshly
  compiled at opt-level 0 with the verified Linux amd64 toolchain
  (`6644108cdb6d2ad6b273cb289a118069243d87b6af09d9154e5f79056ddae5b4`,
  SQL executable SHA-256). The unchanged parser source and dependency trees
  permit reuse of the retained exact-pin parser executable
  (`28a7992241d7650045db2ee6a0e4a3b7ead0d60946b44dbe7ec2206b41e368ef`).
- Bind-OSS corpus and packed TypeScript runtime:
  `a52e50cb03e8aa085095b9dec7c52f3ad41186d7`. All 777 corpus vectors are
  byte-identical to that commit; all 66 installed package files match
  the verified packed tarball. All 41 retained disagreement cases are
  unchanged. The independent constructed-value oracle from `f6809828`,
  strict diagnostic codes and exact numeric comparison are unchanged.
- ClickHouse 26.3.72.6, digest
  `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`.
  Only cached images, a loopback-bound disposable fixture, read-only SELECTs,
  capped tmpfs, one SQL worker and a no-network runner were used. The
  initial 1.5 GiB container's golden run stopped with memory-limit error;
  one bounded 2.5 GiB retry completed. No toolchain rebuild or live storage.

### Narrow conversion correction

`bps_to_json` retains the exact numeric text under the JSON tag. An explicit
string cast now extracts only a complete JSON numeric scalar (allowing
surrounding JSON whitespace) and returns its original token, without
binary64 or integer conversion. Objects, arrays, JSON strings, booleans and
null still fail the cast. Implicit string finalization and the existing
hash coercion path are unchanged. Neither #45's numeric domain, scale or
timestamp policy nor any schema or gitlink was changed.

### Local results

| Check | Outcome |
| --- | --- |
| New private object/args controls, old SQL | 10/22 passed; all 12 numeric cases fail with `cast_failed` |
| New private controls, corrected SQL and retained Mesh | 22/22 each, including signed zero, exponent spelling, nonnumeric refusals, implicit failure |
| All private SQL fixtures | 175/175 (173 evaluated, 2 documented refusals) |
| Strict public goldens | **777/777**, 749 evaluated, 28 documented refusals |
| Retained actual disagreements | **41/41**, all SQL evaluated |
| Historical seeds v1 / v2 / v3 | 200/200, 100/100, 200/200 |
| Seeded controls | 4/4 caught and replayed, clean 777-vector baseline |
| Current seed, 600-second PR lane | **2,750/2,750**, 2,400 evaluated, 350 documented refusals, 600.558 s |
| Harness / SQL fixture option tests | 24/24 and 3/3 |
| Ownership checker and tests | pass with required `shared` label; 33/33 tests |
| Trusted active law inventory and preservation against landed main | 26/26, no requirement changes |
| Law and pending-law gate unit tests | 19/19 and 24/24, canonical temporary directory |
| Pending law gate | **FAIL**: 7 qualified unsupported; three parser inventories fail (E0069, E0004, E0069) |
| Exact-pin compiled matcher / parser | 18/18 / **FAIL**: SIGSEGV after 23 named passes |

All strict differential lanes have zero disagreements and zero diagnostic-code
differences. In the 600-second run 1,341 constructed cases checked 3,441
expected fields; the unchanged oracle counted 54 literal-collision, 33
structured JSON number, and 4 timestamp-domain exclusions. Those fields
remain subject to pairwise comparison; no new exclusions were added.

The #77 loop-scope fix source still exists at local Mesh commit `5b4db57b6`;
the prior fixed compiler executable was not available at that worktree's
target paths. No expensive duplicate build or test-only pin was introduced.
The exact-pin native crash and #78 checked-context failures remain gates,
not accepted unsupported results.

Remaining: land/qualify the Bind-OSS candidate and pin the published
artifact, qualify and land #77/#78 and their D19 bump, full GC stress and
3,600-second nightly, fresh independent Sol review and all required hosted
checks. The public workflow references have not been switched to an
unpublished commit, and no cross-runtime domain decision has been made.

Raw evidence is in `.build/pr47-sql-json-string-receipts/` in the local
qualification worktree. The receipts identify the tested source and
exact artifacts; the documentation commit only records these results.

| Raw report | SHA-256 |
| --- | --- |
| `goldens/report.json` | `518d379271d4954facff6402af80e84bcc321ad1412d6fac32671a99aba00a81` |
| `retained41/report.json` | `cd5d554b049d7695bdf3ca549e05f6d271b1f275c78e3a9132aad21489921066` |
| `bind-t216-v1/report.json` | `608a7371fed41db16124a87e8b7319485ac3139fd698b515993829cf16057b02` |
| `bind-t216-v2/report.json` | `0b4b1e32b6f47536a2369e4da6fe63d338be6b8b6699b48e93a2ca4375c7b56b` |
| `bind-t216-v3/report.json` | `83c5b092e0333101a0a818dccf675d7d9904b3c9c6feec576feb0031d620e8d5` |
| `self-check/report.json` | `e381c5fe9fa403164e44ab5b4e5ba7da49688039cf130fbc80f353eece8ad9a4` |
| `current-600s/report.json` | `9ab933e256ac99a98675e974a56cb38971ba2d8aff91b5221f17e5bb5ab8ba99` |
| `private-fixtures-red.log` | `141eebeedcb7c5e2e8d898840e672233b86f17ff31572cb5883ab6ec712b5085` |
| `private-fixtures-green.log` | `61978d89e5699eafab05dbf68614a95a9e607572b586c5b2495eaccf3088b4d0` |
| `private-fixtures-all.log` | `29090eab285ae5e2de0df71deeededbfa92163744b2d0fee80651cf20b47d09d` |
| `private-mesh-fixtures.log` | `04322f1454028f023f3107f26fd1efc4d4ea0ab62adcec388f6baa233bbad55e` |
| `active-laws.log` | `1d5e2230d6ac63997966cc4b0474b2531d1c009512969f272d1e35392f852760` |
| `pending-laws.jsonl` | `4287187c0f57b41fe877b814808a005280a005d4da92deefdd55870e4dd72fa2` |
| `matcher-pin.log` | `ccc8cedfb3ba1d488691f3012b5d41b4a929dd4cd17f85cf5c129232f477bc01` |
| `parser-pin.log` | `14a432d389702ad8c140de23ef8963976e7fb8e5af7e76bc87c52b51a4b921f0` |

## December 2, 2026 — Candidate pin `768c8edf` and constructed-value oracle

**Decision: hold.** Local evidence on an unpublished branch. The candidate
pin belongs to the unmerged D19 bump (#65); this branch must not be published
before that lands. The section below this one records the older `f8050490` pin.

Source: PR #47 head `03ac762f` with main `4b44d3d` and `vendor/mesh` at
`768c8edf54514d732982a986853ab7a8d55eeb86`. Mesh binaries came from the
verified Linux x86-64 artifact for that commit, run in Docker. The corpus,
TypeScript runtime and ClickHouse revisions are unchanged from below.

The golden, seeded-control, fixed-seed and pending-law runs preceded the merge
of main `4b44d3d` (from `e1bd800`), which adds only the registry snapshot
package, its migration, workflow and gate report. The 600-second run, the
Python tests and the registry snapshot checks ran after it.

| Check | Result |
| --- | --- |
| Golden corpus, strict codes | 761/761 (733 SQL evaluated, 28 documented refusals) |
| Seeded controls | 4/4 caught and replayed |
| Harness unit tests | 24/24 |
| Seeds v1 / v2 / v3 | 195/200, 99/100, 194/200 |
| `bind-t216-current`, 600 seconds | **1,921/1,950**, 29 disagreements; 0 diagnostic-code differences |
| Matcher tests, normal and `MESH_GC_STRESS=1` | 18/18 both |
| Parser tests, candidate pin | **FAIL**, SIGSEGV after 23 tests |
| Parser tests, pin plus the Mesh fix below, normal and GC stress | 42/42 both (macOS arm64 debug build) |
| Active laws, `otlp_retry` and `registry/snapshot` | verified |
| Pending laws | 3 registry slot files qualified unsupported; **3 parser files FAIL inventory** |

### Parser crash: root cause

The crash is a Mesh lowering defect, not a parser or tuple-layout defect. For
`for (line, value, tail) in ...`, the compiler lowered the loop body before
the pattern's names were in scope, so `tail` resolved to the builtin
`mesh_list_tail` function instead of the string. A body that reads an outer
variable with the same name is affected in the same way.

Mesh commit `5b4db57b671d0a29c288a2b2f97621211ec66568` (local branch
`t3/pr47-loop-pattern-scope`, based on `768c8edf`, not pushed) lowers the
pattern first and adds a regression that aborts on the candidate pin. The
`e2e_language_fixes` suite passes 220/220 with it. The rest of the Mesh suite
was not run. The Bind test keeps its `tail` binding; no workaround was added.

### Constructed-value oracle

Clean generated cases now carry expected field results computed from the
bindings the generator chose, so an error shared by all three runtimes fails.
In the 600-second run 962 cases carried the oracle, checking 2,473 fields in
each evaluated runtime with no mismatch. Adding it left the specs, inputs and
seed mappings unchanged.

68 fields had no oracle value and are counted in each report: 36 where a
binding contains a template literal, 29 structured JSON numbers and 3
timestamps in the open #45 domains. Pairwise comparison still covers them, and
it is what reports the 29 disagreements. Mutated cases have no oracle.

### Remaining disagreements

All 29 disagreements, and all 12 in the older seeds, are `as_json` number
precision. Mesh and SQL agree on the exact value; TypeScript returns the
binary64 rounding (`9007199254740993` becomes `9007199254740992`). No other
field or category disagrees. The plan sets no JSON number domain, so this
needs the [#45](https://github.com/snowdamiz/bind/issues/45) decision and then
a change in the public TypeScript runtime or the shared contract.

### Pending parser laws

The candidate's contextual imports do not cover these obligations. Unchanged,
they fail inventory with E0069, E0004 and E0069. In isolated experiments with
explicit context imports, `ScanInput` and `FieldValue` are rejected with V0101
because only Int, Bool and tuple fields are supported. M17
([#41](https://github.com/snowdamiz/bind/issues/41)) still has to add this.

### Still required

- #65 merged, and the Mesh loop-pattern fix merged and pinned.
- M17 support that lets the three parser obligations reach a checker verdict.
- The #45 decision and its runtime change, then zero disagreements in the
  600-second PR and 3,600-second nightly runs. The nightly run was not attempted.
- The full golden corpus under `MESH_GC_STRESS=1`, which was not run here.
- Hosted required checks and a fresh independent Sol review.

Raw reports are in `.build/pr47-d19-receipts/` in the qualification worktree.

| Raw report | SHA-256 |
| --- | --- |
| `golden/report.json` | `835b270e535dde5fa248c152608af09b6006d0ec89504ee803f951bea623c764` |
| `self-check/report.json` | `5ec27ecbedee4ed24bb88880390e2ee1875a8a080163b1348fb32e080e0d5ada` |
| `bind-t216-v1/report.json` | `079c57b16d89a86df55a321b16dd7de24bec1ee8d92e4f2f480f0a605582a2f1` |
| `bind-t216-v2/report.json` | `9f3b8d78b6cadc10b54d9cbc04b60dd80b1aa5c8a058cb07d326dc34f86c47cf` |
| `bind-t216-v3/report.json` | `b849a43e157efa4d5230c1957c3d8f1e374b0f5668e55d8100bb9b1a01a6f868` |
| `current-600s/report.json` | `5668d2251a7d64aa48eece893f03a5d53ff50877ef17b57397cdc9b49a703a04` |

## December 2, 2026 — Retarget to the integrated law gate

**Decision: hold.** This is a local qualification receipt, not an assertion
that the required merge checks or the nightly run passed.

Tested source: `3a679a6dbee57b2e97fbce3749eeaa30b1d9a26b` (PR #47 head
`a93060981cc999308cb92f625bf4239c80c0b4e5` integrated with
`aab712f180573ddeb6b3069c210e7307252b2c0d`, the current main).
The gitlink is unchanged: `f8050490b4c5729505fa6028deaa2dd2607fb789`.

### Hosted infrastructure vs. actual source qualification

The original failed hosted [toolchain](https://github.com/snowdamiz/bind/actions/runs/46735223535/job/142957142244),
[trusted law compiler](https://github.com/snowdamiz/bind/actions/runs/46735223712/job/142957143705),
[candidate law compiler](https://github.com/snowdamiz/bind/actions/runs/46735223712/job/142957144422),
and [differential](https://github.com/snowdamiz/bind/actions/runs/46735223739/job/142982452323)
jobs have no executed steps or downloadable logs. Their check-run annotations
say the jobs did not start because recent account payments failed or the
spending limit needs to be increased. This explains the hosted failure; it
is not evidence for, or against, any parser result. Billing changes and
retries are outside this task.

### Actual local evidence

- Exact pinned macOS arm64 compiler and runtime archives from the clean
  `f8050490` source checkout; the compiler reports
  `meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`.
  Fresh Mesh parser and SQL compiler executables were built at
  `--opt-level 0`. A separate verified Linux x86-64 hosted artifact at
  the same pin also built both runners. The Linux vector-runner wrapper
  returned an I/O error locally; the differential numbers below use the
  macOS runner executables instead.
- Corpus `ffc78700fe0ed132e442f4ad79bbe432828d228a`, packaged TS source
  `12ccdcb5d12bf14eb16a7d1bf4ff0b8e4ae0bcf8`: downloaded by exact GitHub
  revision, compared the complete `spec/vectors` trees byte-for-byte,
  built and packed TypeScript, installed into an isolated prefix, and
  executed the package CLI with Node 22.23.5. ClickHouse 26.3.72.6 used the
  recorded image digest `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`
  in an isolated, loopback-bound local container with one SQL worker.
- Python harness unit tests: **20/20**; SQL fixture option tests: **3/3**.
- Exact corpus: **761/761** passed in 126.782 s with strict error codes,
  733 SQL evaluations, 28 documented SQL refusals, zero disagreements and
  zero diagnostic-code differences.
- Trusted active-law inventory at `aab712f`, followed by the trusted
  gate's candidate check with the same pinned compiler: both health and
  retry requirements verified and preserved, zero changes. No active
  law was removed.
- **Pending-law gate FAIL**: isolated inventory of all three production
  obligations failed, two with E0069 (unknown `ScanInput` / `FieldValue`)
  and one with E0004 (undefined `decimal_integer` despite private import).
  These are neither verified laws nor accepted unsupported-model verdicts.
  The verifier's result-law expected-function typechecking does not bind
  the imported production types/helpers; M17 [#41](https://github.com/snowdamiz/bind/issues/41)
  tracks the checked-context capability. All three obligations and the
  gate are retained without weakening.
- Matcher: **18/18** compiled tests passed. Parser compiled suite:
  **FAILED** on the exact pin on both macOS arm64 and Linux x86-64
  after 23 named tests passed, with T0101 (SIGSEGV). The test suite and
  assertions are retained. Root cause is not established; this is a native
  failure and is not a corpus comparison failure.

### Historical deterministic generated cases

All previous seeds were executed with `--strict-error-codes --minimize
--max-reproducers 100 --sql-workers 1` against the same three live runners.

| Seed | Cases | Passed | Disagreements | SQL evaluated / refused | Failing indices |
| --- | ---: | ---: | ---: | ---: | --- |
| `bind-t216-v1` | 200 | 195 | 5 | 177 / 23 | 3, 47, 114, 177, 183 |
| `bind-t216-v2` | 100 | 99 | 1 | 91 / 9 | 74 |
| `bind-t216-v3` | 200 | 194 | 6 | 171 / 29 | 91, 93, 103, 144, 157, 174 |
| **Total** | **500** | **488** | **12** | **439 / 61** | |

All 12 are the known structured `as_json` number-precision disagreement:
Mesh and SQL preserve the same numeric value, while TypeScript returns a
rounded number. There were no diagnostic-code differences and no other
pairwise disagreements in these 500 cases. The other 12 historically
disagreeing case IDs now pass at these exact revisions. This is evidence
that the previously made parser/corpus corrections work, not a new policy
decision. All 12 remaining witnesses were minimized and retained; the
comparer still fails on them. No choice about the cross-runtime JSON numeric
domain or the other unsettled numeric contracts in
[#45](https://github.com/snowdamiz/bind/issues/45) has been made.

### Seeded disagreement controls

A fresh complete 761-vector strict baseline again passed, then
`self-check --strict-error-codes --sql-workers 1` caught and identically
replayed all four seeded differences in independent runner processes:

| Control | Vector |
| --- | --- |
| TS float ULP | `vec_hole_int_to_float_field_016` |
| Mesh integer precision loss | `vec_hole_word_before_comma_id_lit_019` |
| SQL dropped-to-missing status change | `vec_tr_int_hole_overflow_string_drop_020` |
| SQL unexpected refusal | `vec_hole_word_basic_001` |

Total elapsed: 96.883 s; baseline clean, 4/4 caught and 4/4 replayed.

### Additional required checks

The one local `MESH_GC_STRESS=1` Mesh-only golden attempt was deliberately
bounded: the first three suite comparisons completed, the fourth
(`04-transforms-core`) was still running after more than three minutes in
that suite, and the owned process was terminated (exit 143). Full stress
conformance and stress parser/consumer tests are **not qualified**.

The recovered generator marks clean construction with
`oracle_expect_match`; the comparer checks that matching occurred, but
generated cases do not carry independent expected field values as golden
cases do. The §17 constructed-value oracle is therefore incomplete in the
recovered harness. Keep the pairwise value and strict diagnostic checks,
and add the independent value oracle before declaring the task complete.
No seed mappings, comparison expectations, or timed workflow budgets were
changed by this retarget.

### Bounded sample of the current seed

`bind-t216-current`, indices 0–199, ran with strict diagnostics and
minimization: **199/200 passed**, 171 SQL evaluations and 29 documented
refusals, one disagreement at index 140 (`as_json` numeric precision),
zero diagnostic-code differences, elapsed 73.466 s. The minimized case
was retained. No new settled-domain discrepancy was found in this sample;
there was no justified private runtime parity edit. The sampled lane is
not the required 600-second PR run. Neither a new full PR-duration nor a
nightly run was attempted after establishing the repeatable disagreement,
native test failure, and pending-law gate failure. The unchanged CI
workflow still requires 600/3600 seconds and zero disagreements.

### Receipt provenance and remaining merge conditions

Local raw reports, all minimized witnesses, compiler/runtime hashes and
native/checker logs are preserved under `.build/pr47-receipts/` in the
qualification worktree. The tested source commit above differs from
the receipt commit only by these documentation updates; no harness,
runtime, or workflow code changed after the measured runs.

| Raw report | SHA-256 |
| --- | --- |
| `golden-macos/report.json` | `52ee4c6524e1d1ccf236c6b93c0d934418e6cd3764d2dbfb1eaba6743524e423` |
| `self-check/report.json` | `fcb246741cd2f60c2e0fae64397cc9cba2b0540e22dafdf7ab06c2ec24bd86f7` |
| `bind-t216-v1/report.json` | `6e0328f2f74307ae433d6d8139d09509574f893706d4048a41ab25f6c5c2f237` |
| `bind-t216-v2/report.json` | `2a7d166d38ae904e38db1001306063cefdfed916e58f51ecc7155a4b9ef34ea3` |
| `bind-t216-v3/report.json` | `a62eb384df3df1247732b8a600cd14246af71719b7c69d7980aa9251e30b2aa3` |
| `current-sample/report.json` | `330b4e55e7d0c953ce82f0e02d451b254618402eaeb47f3b74718f208a47c707` |

Still blocked: hosted infrastructure and required checks; M17 checked-context
binding; the exact-pin native regression/stress qualification; #45 numeric
domain agreement and public runtime follow-up; the constructed-value oracle;
full timed PR/nightly agreement; and fresh independent Sol review of this
protected-path PR. No merge authorization or gate exception is inferred
from this receipt.

## Current landed-public consumer handoff (2026-12-02)

Bind-OSS #10 is merged at `72ecfb1734357b3b77696bfd4b8a8f43304a185d`
(tree `8012aacbe0eab37eb142185245b47af3147634a7`), with 933
public vectors (905 SQL-supported and 28 documented refusals).
The generator, constructed oracle, canonical codec and comparer are now
consumed from the exact shared public checkout; the four duplicate
Bind files are removed. The temporary placement-only pin has been
replaced by the actual landed pin. See
[the exact source and public hosted evidence](parser-core-relocation.md).

The actual combined R5 correction is an ancestor of the local migration
candidate. Its branch-only run 46885691957 has passing candidate/toolchain
and laws per coordinator report; conformance is still pending at this
handoff. No final current Bind private 933-vector/522-fixture execution
or strict 3600-second PR differential result has been obtained here.
Fresh independent full/protected source review, all current required
checks and the actual 3600-second run remain mandatory. The #45 domain
decisions and separate [re-entry gaps](parser-json-consumers.md) remain
open; the gate does not waive their disagreements.
