# T2.1.3 lexer pending source proposal — exact isolated evidence

**Source proposal only: current combined inventory and verification not
run. T2.1.3 and M17 support remain unchecked.** No active promotion,
demotion, acceptance or gate waiver. Existing pending files and their
historical documentation remain unchanged.

Under AGENTS §8, section 17 and [M17 #41](https://github.com/snowdamiz/bind/issues/41),
genuinely unsupported *new* laws wait in `laws-pending/` with their
compiled regression tests retained. This adds the ten new laws from
reviewed source `9863a4b1356405295281b54eaefc246dfb7bf973` at their original basenames,
byte-for-byte, outside the ordinary `laws` root. These are all nine
missing lexer classes (quoted needs two stages). The prior numeric
cursor and the two conversion obligations are the three untouched
historical pending controls. No code or test changes.

## Exact source and evidence authority

- Exact current-base local source: Bind `6702d30f10f39014f7547b8ec40b20c00d17d39c`
  (tree `c268d3b36d923c73b17cfd82060a55304d993e06`; local recorded `origin/main`
  checked against the requested exact main), Mesh
  `ebd49fece6a0d000604eb2c4c7e4b1b20c587469`.
- Archived reviewed law source: `9863a4b1356405295281b54eaefc246dfb7bf973`
  (tree `d74a8a3105e1da72b48f61e87daa480cd72ef062`), draft tree
  `2364b67e3fb640bce2e20f901f72a5252ebfc2c7`; immutable evidence-only descendant
  `52e654252d3515e0432cea6e7061145aa5003d59` (tree `2a75c1499204bbf81a4010451db5d222cbd6a73f`).
- The 24 parser/record files on current base are exactly the same Git
  modes, blobs and SHA-256 as the historical trusted subject
  `2808d0af50f51790d4e0a0f396e3d0a66fbff27a` and the archived reviewed source with the
  thirteen draft-directory files omitted. Domain/section-5 text,
  sections 17/18/21, AGENTS, tests, dependency manifests, public corpus
  pin, parser-differential sources and CI gate scripts also match by
  Git identity. Original `../record` dependency and normal
  `[verify].law_roots = ["laws"]` remain literal unchanged bytes.
- Independent terminal audit of run 46961884591 attempt 1, head
  `684eff396b3e10aafdf5279d04fb25e285e7dbb0` tree `1541dd0f28a806444e2957942b6cf73d5375d76e`.
  Its diagnostic receipt collection/authentication passed, but the
  run intentionally concluded failure by final exit 1. No gate PASS.
  Retained audit: `~/.t3/artifacts/bind-t213-run46961884591-independent-terminal-audit/`.
  All 687 checksum members rechecked. Exact SHA-256:
  - `SHA256SUMS`: `0f19989b59d75fa7285d346dbceea16efef9c817ff3f4bc0cea17a51a25aebce`
  - `terminal-audit.md`: `34fd5259c606b6027eac254d98ca2f7fcc9a05bca2aa72476503ed71d5cd543b`
  - `independent-verification.json`: `691d9331218ba7d349a265e25d2061742f8c3740f1ec690fa26eff2aad701029`
  - Sealed ZIP artifact 15652490082:
    `8c80480b508e6ad35110514ee2b9235437f0c329a65d2d48b3e3da7e85d763ba`.
- [Source/observation manifest](t213-lexer-pending-evidence-46961884591.json)
  carries each old/new path and Git blob/source SHA-256, all exact
  historical target/requirement identities and six statuses, full
  source comparison and the unchanged archived source contract
  (class formulas, named regression/golden links, and unresolved
  token override). The archive contract's `not_run` fields refer to
  the original source review, not the later isolated observations.

## Historical isolated observations — not current verdicts

For **every** row, native and reference inventories returned exit 0
and bound the exact single target at its original archived law path.
All four actual verification modes (native ordinary, native
independent `--verdict --emit-proof`, reference ordinary, reference
independent `--verdict --emit-proof`) returned normal exit 1,
**V0003 `law-unsupported`, `unverified`**, with the same exact
first limitation. No target was missing, verified or falsified, and
there was no crash or disagreement. The historical requirement digest
is attached to the observed archived location; fresh inventory at the
new pending location must recover/check requirement identity, not
assume that a relocated law has a new verifier receipt.

| Class | New pending law (unchanged basename/body) | Target | Actual first unsupported model limitation | Historical requirement digest |
| --- | --- | --- | --- | --- |
| word | [`word-scalar-end.law`](word-scalar-end.law) | `ParserRuntime.Scan.scalar_end/4` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `04634046e8423a61180107ce0a13a13a0f65533a777ca5de639087f83a2f7421` |
| uuid | [`uuid-end.law`](uuid-end.law) | `ParserRuntime.Scan.uuid_end/2` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `4017bbc084060a7a9699b3a8337bffb96347dacb860d947cb408c76bd4ba0cfd` |
| hex | [`hex-end.law`](hex-end.law) | `ParserRuntime.Scan.hex_end/3` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `163ac40474c85a36fd6f4cecf97e961b5d1cd86c75f18f4f107746b35e7610cf` |
| ip | [`ip-end.law`](ip-end.law) | `ParserRuntime.Address.ip_hole_end/3` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `2db354cf5fd7860fbfdcd74e07f1449c05a867f3562424f1022c69ea21da66cc` |
| time | [`time-end.law`](time-end.law) | `ParserRuntime.Timestamp.time_hole_end/2` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `96db4103214b7048ae5afecd6872729451f7afdac3d1afa2d2446bb86d8c9b27` |
| quoted | [`quoted-end.law`](quoted-end.law) | `ParserRuntime.Scan.quoted_end/3` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `d664ffad83f02d930e0ba43666b33509666de4cad3c42fe51f88cc95ca43bab7` |
| quoted | [`quoted-value.law`](quoted-value.law) | `ParserRuntime.Scan.quoted_value/4` | contextual proof model does not support checked signature type `Result<String, String>` | `12d3c8d6cd6d6f066a41eb4e0116281ed1cbb1c913e436d2bc905c2da383d6ac` |
| json | [`json-end.law`](json-end.law) | `ParserRuntime.Scan.json_end/3` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `78a2bc2bf2a8446547393456fcb8a2d5fc13899ee03eeb8e4f12a1210d3c6875` |
| until | [`until-find-literal.law`](until-find-literal.law) | `ParserRuntime.Cursor.find_literal/5` | contextual proof model does not support checked signature type `String` | `b1726d6ef7f17075b52d872895918a695007e6851ed0a5db53eb477616bed124` |
| rest | [`rest-text-capture.law`](rest-text-capture.law) | `ParserRuntime.Scan.text_capture/3` | contextual proof model does not support checked signature type `Result<(Int, ParserCapture), String>` | `2df680dd7d3e0e4e79bdf6d8b4209628233cabcd5ab3f7e8f65d0227c253660d` |

The three pre-existing files below were only control observations at
the exact historical pin. Their source, placement and historical
README text remain unchanged; no new current classification, gate
result or acceptance is conferred on them.

| Historical control | Target | Actual first limitation | Historical requirement digest |
| --- | --- | --- | --- |
| `laws-pending/number_end.law` | `ParserRuntime.Cursor.number_end/4` | contextual proof model does not support checked field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` | `01953da6ca106ab5e24ecb7bc7cced4af833a7de06e54669e85f92a2cf0e9937` |
| `laws-pending/seconds_milliseconds.law` | `ParserRuntime.Value.seconds_milliseconds/1` | Private helper law proof model does not support checked signature type `String` | `eb6bbc6462764137a9053c388d003fc8689aa42a8078c10c5449c08122b36a05` |
| `laws-pending/unix_integer.law` | `ParserRuntime.Transform.unix_integer/1` | contextual proof model does not support checked signature type `Result<Int, String>` | `bf274418257f3fc619f5eb35f22724cd1e1a52c2eeeefcc9e9516957368056ce` |

154 slots: 111 executed, 43 skipped, zero missing/failed; 532 members
sealed. 26 bound individual inventories (13 × 2); 52 individual
V0003 verification receipts (13 × 4); no proof/assurance.
Both ordinary-root controls had no laws: eight actual native/reference
inventory/ordinary V0002 exit-1 empty output receipts and four
independent skips `ordinary-root-no-law`. This is not verified or
unsupported (there is no law to verify), and not a missing receipt.
All 39 replay slots (13 native detached, 13 native project-bound, 13
reference export replay) skipped `no-export`; 52 raw proof slots empty.
No proof artifact, replay, Z3/Lean solve or independent proof-checker
execution. Later model limitations may be masked by the first reported
typed boundary; no claim of later model acceptance, proof equivalence
or behavior. At the exact pin contextual authored proof may still
be required (V0002). See archived evidence checkpoint and exact
independent terminal audit.

## Regression and golden links

All nine class entries, ten target source expectations and original
focused regression/golden links are preserved in the JSON's
`archived_source_contract.classes`. The unresolved token-override
links are in `archived_source_contract.token_override_contract`.
Named tests remain in [section5.test.mpl](../tests/section5.test.mpl).
Public corpus revision `72ecfb1734357b3b77696bfd4b8a8f43304a185d`,
vector tree `237d295a0f98a8f52609904f37b9d33b93f5c3f4` (933 vectors).
The exact earlier #47 independent audit passed 933 normal and 933
GC-stress goldens on tree `2afa708641fa40d34fd66f8f90e179fd38fabf14` at this pin, run
46917459030/jobs 143589872655 (normal) and 143589872481 (GC). Its audit
verdict SHA-256: `d153a5ce754a21aaf6e9558070f17c91a02bd1a200a9464560644813435845ae`.
That is historical conformance evidence, not a new combined-current
law or golden receipt. Run 46961884591's unchanged producer completed
25 Mesh regression suites, including 42 section-5 tests, not a new
full golden/GC gate.

## Required independent review and current gates

1. Fresh independent source/evidence review of this exact local
   proposal, the historical sealed identities and the unchanged
   class/dispatcher contracts. #39 ordinary retry takes precedence.
2. On a separately authorized exact current candidate/pin, use
   trusted source-compiled toolchain provenance and committed scratch
   copies with `../record`. Inventory **all thirteen together** under
   `laws-pending` in scratch (not the actual package manifest) and
   verify ordinary and independent modes as applicable with actual
   native/reference receipts. Check exact target set, original
   requirement identity, locations, any diagnostics and proof/replay
   applicability. Cross-law interactions are not excluded by isolated
   historical results. Do not assume or prefill current V0003.
3. Run the unchanged normal `scripts/ci/check-pending-laws.py` gate
   on the exact current source (it uses **one-file** isolated copies);
   it does not replace the requested separate combined-current check.
   Retain ordinary verification/preservation as applicable, named
   regressions, and 933 normal plus 933 GC-stress goldens on the actual
   candidate. Keep each receipt source/pin-bound. Do not change gate
   rules or claim qualification until actual applicable checks pass.
4. A missing target, binding failure, crash, disagreement, falsification,
   or newly verified obligation is a distinct result, not an unsupported
   reason to quarantine an active law or hide a requirement. M17 remains
   open for typed frontier support and later real requirements; no
   invented weakening. No acceptance or promotion in this checkpoint.

The following is the **exact archived requirement text**, not a new
proof, and references the archived source manifest (preserved in the
JSON above). It retains the intended coherent input restrictions and
the full unresolved dispatcher/token-override selection and capture
equations; none of these comment-only domains is a checked premise.

## Domain and interpretation

Read section 5's hole classes, section 17's law requirements, the parser
README's text semantics, and the actual cursor/dispatch source together.
All draft domains use the exact coherent `ScanInput` from `scan_input`:
`raw = UTF8(text)`, `bytes = Bytes.to_list(raw)`,
`size = Bytes.length(raw) = len(bytes)`, `0 <= size <= 65536`.
The individual law comments specify cursor bounds. These are **intended
caller-domain restrictions**, not checked premises. The pinned result-law
grammar permits a premise only by selecting a real public compiled Bool
predicate with the exact target parameters; no such predicate exists
for these domains. Do not pretend the comments constrain verification,
add a synthetic predicate or replace the real target. A future admitted
model must either express those actual domain restrictions or establish
the total behavior on the full checked domain.

Let `B` be the input bytes, `N` its size, `a` the starting offset, and
`S(a,b)` the exact UTF-8 decoding of bytes in `[a,b)`, a Result. A cursor
can return its starting offset to mean no nonempty match, or -1 to mean
the structural close is absent. Neither convention is a field parse
failure. No matching law implies a field conversion result.

Scalar word, integer, float, hex and IP use the first occurrence of an
immediately following literal as the bound; the entire bounded lexeme
must be valid and nonempty. Without such a literal they select their
natural cursor end; adjacent holes do not backtrack. UUID/time/quoted/JSON
are self-delimiting; their internal grammar wins over following literal
occurrences. Until/rest can return empty text. The enclosing parser
checks the literal and whole line afterwards. Redaction token dispatch
is not part of these isolated cursor contracts, but is an unresolved
part of the full scan_hole contract specified below. Rest and Until
select their captures before token probing. Other classes may take a
bounded scrub token instead of an ordinary lexeme; later
`scan_segments` applies inner-edge span masking.

The oracles intentionally enumerate prefixes, delimiters or grammar
weights, not the production recursive scans. They need not be linear
(they are requirements, not a replacement production parser).
`word-scalar-end.law` selects the *actual* private `scalar_end/4`, with
an explicit Word branch and independent expectations for all other
values of its class parameter. Its IP and numeric/hex reference
expressions repeat those in the standalone cursor requirements so that
it can stand alone without a law-local cross-module helper; it does not
replace or change the existing numeric pending law. In the IP grammar
the value 99 is an invalid-group weight greater than any possible valid
IPv6 group count. Time uses the pinned runtime's calendar decoder for
date/zone validity, not any production lexer cursor, and normalizes
syslog in leap year 2000 solely for lexical admission (field conversion
can use a different year). Quoted value uses the pinned JSON string
decoder for Unicode/escape validity and diagnostic results, but
independently re-encodes single quotes and apostrophe escapes by escape
parity; the structural cursor intentionally accepts more than the
decoder. JSON end is likewise structural; matching bracket types,
object/array grammar, the parsed value, and exact original JSON spelling
must not be inferred from depth alone. The structural oracle now
projects each byte to a single ASCII symbol, retaining quotes,
backslashes and both bracket kinds, then removes complete quote
units and tests bracket-prefix depths. It has no UTF-8 decoding
precondition on a recursive suffix: at=2 in UTF-8 `{é}` sees the
continuation byte 0xA9 and returns 4 at depth 1. Initial callers still
start just after an object/array opener; recursive entries cover all
byte offsets through EOF and positive depths, including immediate
depth-130 rejection. Rest reconstructs the selected byte list; its
`Bytes.from_list` error is a distinct, unreachable domain violation
for a coherent ScanInput, not a UTF-8 error. The subsequent
`Bytes.to_utf8` Result preserves the exact decoding error.

## Exact remaining composition requirements

The following equations are part of the intended class contracts, not
additional claimed bound laws. They make explicit what is not proved
by a helper-target result law. `H` means the real public
`ParserRuntime.Scan.scan_hole(src,a,class,following,remaining)`.
Following literal context is the actual `None` or
`Some((lit,scan_input(lit)))` from `scan_segments`. The following
selection equation is part of the full intended requirement; it does
not condition the ordinary grammar branch on what the implementation
happens to select.

### Token override selection and capture (unresolved composition)

Define `t` independently from bytes at `a` (no calls to actual token
selection):

- A known token prefix has the exact shape `<K>` or `<K:P>`, where
  `K` is in the fixed set below, and `P` is one or more bytes in
  [33,126] except `<` and `>`. Its endpoint is immediately after the
  closing `>`. The kind grammar is `[a-z][a-z0-9_]*`.
  Known kinds at the exact source:

  `address, auth_header, card, email, free_text, hash, high_entropy,
  ip, jwt, kv_secret, long_digits, name, phone, private_key,
  pseudonymous_id, redacted, secret, url_credentials, us_ssn,
  vendor_token`.

- If no known-token prefix exists, a complete inner-edge prefix
  `<K:~[0-9a-f]{64}>` with the same kind grammar (including custom,
  not necessarily known kinds) gives its endpoint. Otherwise set
  `t=a`. This is the selection precedence of
  `scan.mpl:217–259,341–346`; payload classification does not change
  the captured bytes. In particular an ordinary unknown marker or
  unknown final pseudonym is not a token override.

For `class` other than Rest and Until, set
`O = (t > a) && Boundary(t)`, where

| Context | Boundary(t) |
| --- | --- |
| `Some((lit,_))` | `B[t:t+len(UTF8(lit))] = UTF8(lit)` in bounds |
| `None`, Word | `t=N` or `B[t] in {9,10,13,32}` |
| `None`, every other non-Rest/Until class | `t=N` or `remaining != 0` |

The complete selection requirement for H is:

1. Rest or Until uses its own equation below, **before** token
   selection, regardless of any token prefix/boundary.
2. Otherwise, if independently computed `O` is true, expect
   `S(a,t).map(s => (t,CapturedText(s)))` with exact propagated
   decoding error. This is raw text even for IntegerHole, FloatHole,
   Quoted or JsonHole; no typed or decoded capture, no consumed
   following literal, and no `InnerEdgeCapture` at this stage.
3. Otherwise, apply that class's ordinary equation below. In particular
   a known or inner-edge prefix without the required boundary does
   not become a special rejection, nor may it override ordinary
   delimiter selection.

This obligation covers `scan.mpl:328–359`; the later nonempty
inner-edge span overlap and decoded-value redaction belong to
`scan_segments` and field handling, not H's raw capture. This
selection/capture equation remains unbound for the same pinned
conditional-law and named-logic limitations described below.
The manifest links the existing token-focused regressions and public
goldens without changing the previous class-specific links.

### Ordinary class equations and first-priority branches

- Scalar class: let `b` be the least exact literal occurrence at/after
  `a` if there is an immediate literal, otherwise `N`. If a required
  literal is missing, expect `Err("literal missing")`; if the class
  cursor ends before `b` in the bounded case, expect
  `Err("incomplete lexeme before following literal")`. Otherwise let
  `e` be the independently specified cursor endpoint. If `e <= a`,
  expect `Err("hole did not match")`; else expect
  `S(a,e).map(t => (e,CapturedText(t)))` for Word/Hex/Ip.
  Integer/Float use their own capture constructors and the retained
  numeric cursor contract. UUID/time use `N` as the bound regardless of
  following literal and the same nonempty text capture/error rule.
- Quoted: a non-quote opener gives `Err("expected quote")`. For opener
  34/39, select the first close of its own kind not escaped by an odd
  run of backslashes, with end `e` just after it. No close gives
  `Err("unclosed quote")`. Otherwise apply the independent
  `quoted_value` expectation to the whole span; map success to
  `(e,CapturedText(decoded))` and propagate the exact decoder error.
- JSON: a non-`{`/`[` opener gives
  `Err("expected JSON object or array")`. With a legal opener,
  let `e` be the first structural close from the independent
  `json_end(src,a+1,1)` formula. No such end gives
  `Err("unclosed JSON")`. Otherwise, decode `S(a,e)` to raw spelling
  `s`, then apply the actual checked JSON grammar/value decoder
  `RecordJson.parse_json_value(s)`, including its depth limit and
  exact preservation of numeric tokens and ordered duplicate keys.
  Expect its exact error or `Ok((e,CapturedJson(s,value)))`. This is
  independent of hole scanning/selection; the existing decoder is the
  authority for the value, not a proposed new JSON parser.
- Until (before token probing): with `Some((lit,_))`, set
  `e = min { i in [a,N-len(UTF8(lit))] | B[i:i+len(UTF8(lit))] =
  UTF8(lit) }`. If absent, expect `Err("literal missing")`.
  Otherwise expect `S(a,e).map(t => (e,CapturedText(t)))`; the
  following literal remains unconsumed. An absent following literal
  gives `Err("until requires a literal")` (invalid compiled spec).
- Rest (before token probing): for all valid starts, independent of
  `following` and `remaining`, expect
  `S(a,N).map(t => (N,CapturedText(t)))`. This includes an empty suffix,
  embedded newline, whitespace, and any valid Unicode. Compiled Rest
  is terminal; there is no nonempty or word restriction.

For these class-conditioned equations, the pinned named-logic parser
does not accept String literals (see
`compiler/mesh-parser/src/logic.rs::atom`), and the named-model
resolver's builtin types/constructors do not include String, Bytes,
Option/Result or their constructors (see
`compiler/meshc/src/verify_logic_model.rs::BuiltinValue::from_name`
and `builtin_constructor`). Private imports are also unavailable in
that named-logic grammar. A genuine result law for `scan_hole/5`
would instead have to cover the entire signature, including the
independently specified token override and all dispatch cases: a
result-law premise cannot select
a class without a real compiled predicate. Public helper imports in a
result law would be interpreted as additional targets requiring their
own laws, not as expected-function bindings
(`compiler/meshc/src/verify.rs::bind_file`, context binder;
`verify_private_helpers.rs::bind` admits only the target's own
checked private helpers). In particular `RecordJson.parse_json_value`
cannot be imported as such a helper. The class-conditioned and token
selection formulas above preserve the exact remaining requirements rather than writing
a fake always-true or self-referential law, inventing a decoder,
or claiming the helper-target drafts alone prove full dispatch.
