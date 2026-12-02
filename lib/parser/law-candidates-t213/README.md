# T2.1.3 lexer requirements — local source-only drafts

Status: **unclassified; not an acceptance or a pending-law qualification.**
Base: Bind `2808d0af50f51790d4e0a0f396e3d0a66fbff27a` (actual #47),
tree `2afa708641fa40d34fd66f8f90e179fd38fabf14`. Recorded Mesh:
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469`. The independent #47 audit
reported 933 public goldens normal and GC-stress passing on the actual
source, plus the prior numeric cursor's pending V0003. This work does not
rerun or extend those receipts. The public golden revision is
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`.

The ordinary `[verify].law_roots = ["laws"]` and the existing
`laws-pending/` remain untouched. This directory contains ten result-law
drafts for nine classes (quoted has two stages), not laws granted a
verifier outcome. The pinned `compiler/mesh-pkg/src/project/laws.rs`
discovers only the configured roots. No discovery/CI knob is changed.
`manifest.json` records the exact targets, formula, evidence linkage,
candidate hashes and baseline Git object IDs.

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

## Potential blockers from exact pinned source (not verdicts)

- All ten use the real checked `ScanInput` context. Its `List<Int>`
  and Bytes fields have semantic layouts, but admission to the
  automatic result model is a different stage. Existing numeric
  cursor V0003 is prior evidence, not a receipt for these drafts.
- The Word target additionally needs the checked `ParserHoleClass`
  sum. IP, word, time, quotes and JSON require closures/collection
  traversal, and several need Regex and Bytes/String operations.
  Time also needs the native DateTime conversion.
- Rest selects the actual `ParserCapture` and dependency
  `RecordJson.JsonValue` (the latter is included to close the
  actual nominal context, not a shadow type). Recursive JsonValue
  lists, tuples, String payloads, Bytes and a String-error Result
  may be additional admission/model obstacles. Until and quote value
  also require String-error Result support. Nothing is classified here:
  even binding/semantic-layout success is not presumed.
- References are written as ordinary expected bodies, using the
  pinned law parser's context/target import syntax. The source-only
  pass did not compile or type-check the bodies. Future actual
  binding diagnostics must be captured verbatim.

## Separate classification handoff (after independent review, #39 first)

1. Preserve this exact local candidate, and have a fresh independent Sol
   reviewer compare every formula to section 5, real source and golden
   vectors, including malformed candidates, byte bounds, decoder
   semantics and the explicitly unresolved composition requirements.
   Do not publish or dispatch qualification as part of this task.
2. Verify the real base/pin and toolchain provenance in an isolated
   qualification copy with the unchanged path dependencies. Record
   compiler commit, binary hash, backend/checker versions, command,
   stdout/stderr, exit status and artifact checksums. Keep trusted
   baseline inventories and receipts outside candidate-writeable paths.
   Capture the ordinary root and existing pending files first; the
   ordinary root has no .law and the exact V0002 empty inventory is
   handled by the existing gate, not a fabricated preservation baseline.
3. In separate disposable package copies (or reset to pristine
   between attempts), copy exactly one draft .law to a fresh visible
   root and configure only that copy's `law_roots` to that root.
   Never mix a binding failure with unrelated obligations or alter
   existing laws/pending sources. Keep one independent inventory per
   target; confirm exact destination, module, visibility/arity,
   requirement digest and source position using
   `meshc verify <copy> --list --json`. Save even failures. Compare
   unchanged baseline roots and prior requirement digests separately;
   do not use an empty or reconstructed baseline as preservation proof.
4. For each genuine inventory, run `--json` and
   `--backend reference --json` separately, then native and reference
   `--verdict --emit-proof <fresh-directory> --json` on the same copy.
   Replay every emitted native artifact, both detached and
   `meshc replay <artifact> --project <copy> --verdict --json`;
   reference artifacts require the exact trusted pinned reference
   toolchain and independent reference replay. Capture exact receipts,
   including missing artifacts or missing tools. Do not retry by
   weakening expected grammar or swapping in a modeled surrogate.
   Use the normal preserve gate as applicable to any proposed final
   placement, retaining original identities.
5. Classify only actual results. A failed inventory is a failed gate,
   not unsupported-model V0003; require the concrete diagnostic and
   source location. Only genuinely unsupported new obligations can
   move to pending under M17 #41 after review and receipt. Native/
   reference disagreement, crash or falsification needs investigation,
   not quarantine or acceptance. Re-check the unexpressed class
   equations with the required M17 support before claiming full
   class equivalence.
6. Separately rerun named compiled parser regressions, all 933 public
   goldens normal and GC-stress and the relevant qualification gates on
   the reviewed source, per the coordinator's queue and #39 precedence.
   No acceptance here; queue nine, no opening, publishing, retargeting,
   merging, policy change, or check waiver.

## Local static receipt

On the exact base above, the source-only pass checked the following
without invoking Mesh:

- Read the exact pin's law grammar, binding/context admission, named
  logic resolver, law root discovery, Regex, DateTime and UTF-8
  primitive source via local Git objects. No submodule checkout or
  compiler installation was needed.
- Metadata: nine classes, ten distinct law files/targets, matching
  production declaration names/visibility/arity and source SHA-256;
  all linked focused test names exist among the 42 existing section-5
  tests. All cited golden IDs exist and their expected match flags
  agree with the exact public vector Git tree (10 suites, 933 vectors).
  This is source metadata, not test execution.
- Checked all nine unchanged Git objects recorded in the manifest and
  all three existing pending source SHA-256 hashes. The active root
  still contains only its README. This preserves input bytes; it is
  not a freshly computed verifier requirement digest.
- `git diff --check`: pass. The track ownership check against exact
  base `2808d0af50f51790d4e0a0f396e3d0a66fbff27a`: pass, only
  structuring touched, no shared label required.

No Mesh checker command, build, runtime test, or forge change
was performed. These static results do not establish Mesh syntax
binding, semantic admission, model support, proof or conformance.

## Source review correction (exact predecessor)

Fresh independent source review of
`aee5b0c660e5b6f8debc07f0dcfc470f49dd9122`
(tree `ec45d43153b5a6d7e99aa8da1d7bd7847885bdf0`) found four
corrections before any checker classification:

| Prior source location | Finding | Correction |
| --- | --- | --- |
| `word-scalar-end.law:55,75`; `ip-end.law:44,64` | Newline after `when` before guard expression | Move guard's first token onto same line; predicates unchanged. |
| `rest-text-capture.law:15` | `Bytes.from_list` returns `Result<Bytes,BytesError>`, not the law's String error type | Explicit construction Result case, unreachable error on coherent bytes, independent UTF-8 Result and exact error retained. |
| `json-end.law:13–18` | Recursive at=2 in UTF-8 `{é}`, depth=1, yields 4 in the inspected scanner, but the old strict UTF-8 suffix decode rejects | Byte-preserving ASCII structural projection; all recursive byte offsets and positive depths, no UTF-8 suffix decode. |
| Dispatch composition, `scan.mpl:341–358` | Ordinary equations depended on actual dispatch not selecting a token; omitted independent selection/capture requirement | Complete independent token prefix/precedence/boundary/capture equation above, with Rest and Until first. |

Pinned source evidence read by exact Git object, not compiled:
`compiler/mesh-parser/src/parser/expressions.rs::parse_for_in_expr`
(the `when` clause advances directly to `expr_before_do`);
`compiler/mesh-typeck/src/infer.rs` Bytes table (`checked_bytes_result`
for `from_list`, String-error Result for `to_utf8`);
`compiler/mesh-rt/src/bytes.rs::mesh_bytes_from_list`,
`mesh_bytes_to_list`, and `mesh_bytes_to_utf8`; and
`compiler/mesh-rt/src/string.rs::mesh_string_slice` (codepoint
indices, exact byte count in the ASCII projection).

Re-run the correction's static receipt using local checkouts containing
the exact recorded Git objects (the checked-out branches do not matter):

```sh
python3 -B lib/parser/law-candidates-t213/source-check.py \
  --mesh-checkout /path/to/mesh-lang \
  --public-checkout /path/to/bind-oss
```

Actual local result:

```text
PASS pinned guard parser and Bytes API signatures (source inspection)
PASS four corrected guards, identical predicates, separate Bytes.from_list/to_utf8 Results
PASS reviewed recursive continuation witness: prior=-1, corrected formula=4; 11 fixed structural reference cases
PASS 9 classes/10 target names, visibility, signatures, hashes; 933 public-vector metadata and preserved regression links
PASS exact earlier pending sources, unchanged roots/production/tests/pin; 4 law corrections, 6 draft laws unchanged
No Mesh source compiled, bound, verified or executed; static reference/metadata only.
```

The finite structural check extracts the projection and quote pattern
from the current law source, and compares the prior strict-decoding
formula on the reported continuation witness. It does not execute
the Mesh law or the production scanner, and is not proof of syntax
admission or universal equivalence. The manifest hashes the script
and records the predecessor and corrected candidate hashes. All
previous class-specific regression and golden references remain;
the added override links cover the unresolved composition only.

The corrected source is for fresh independent review before separate
actual checker inventory/verdict/replay classification. No queue,
root assignment, production or acceptance requirement changed.
