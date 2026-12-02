# Forward tokenizer law candidates

The seven forward tokenizer result-law candidates were originally in
the configured active discovery root `laws/provisional/`. At the landed
D19 pin `749fab8e`, the actual matcher inventory bound all seven and the
independent verdict returned a target-specific V0003 model-boundary
diagnostic for each. The independent history audit found no previously
verified requirement among these seven. Under D20, the exact files
(including their historical inline comments and explicit contexts) are
now retained in [laws-pending/provisional](../laws-pending/provisional/)
with [actual hosted evidence](../laws-pending/README.md#forward-tokenizer-model-boundaries-m17).
The verified `exact_literal_group` remains in the active root
unchanged. No verified requirement moved, and no proof of the tokenizer
obligations or their intended domain is asserted. M17 model support and
the actual post-move strict pending and active gates are still required.

## Reference and intended domain

The actual private targets are `separator_width` (retained unchanged),
`skip_separators`, `scan_end`, `next_token`, `collect_block`, and
`collect_tokens`; the actual public target is `tokenize`. Each expected
body states an independent result using the numeric Unicode code points
and old start-boundary rule, not the new scanner or collector. The
classifier is repeated in the result bodies to avoid assuming a
reference-helper/context-import feature on the recorded compiler.

For an admitted Mesh String, let `raw = Bytes.from_utf8(body)`,
`bytes = Bytes.to_list(raw)`, and `size = Bytes.length(raw)`. Only the
consistent ScanInput with those fields, (0 <= size <= 65536), is in
the internal functions' domain. Its byte sequence is valid UTF-8.
For a valid byte position define W(p) as the byte width of exactly the
separator scalar if p is its lead byte, otherwise zero. Define W outside
the input to be zero. The explicit ASCII and Unicode scalar value lists
in the laws give W independently of the production UTF-8 pattern table.

Define A(p) as
`W(p-1)=1 || W(p-2)=2 || W(p-3)=3`. Let C(p) identify a character
start (byte <128 or >=192 inside the input). A collection entry p is
zero, EOF, or the scalar boundary just after a whole separator. Over the
suffix starting at p, independently enumerate

- increasing starts s in [p,size) with C(s), W(s)=0 and
  (s=p or A(s));
- increasing stops t in (p,size] with (t=size or W(t)>0) and !A(t).

Each stop closes exactly one nonempty nonseparator run: no separator lead
can overlap another scalar, and a stop immediately after another
separator would close an empty run and is excluded. Starts and stops
therefore have equal cardinality N, pair in order, and describe exactly
the pre-change range filter and token-stop rule on this reachable suffix.

For a budget b in [0,65536], let k=min(b,N). The independent collector
result is the first k pairs and a cursor r:

- b=0: r=p;
- N<b: r=size (exhaustion);
- otherwise: r=stop[k-1]+W(stop[k-1]) (last token plus one separator,
  or EOF).

For the block target, b is additionally <=32; the supplied ordered
prefix is the list already emitted by that leaf and its length plus b
is <=32. The expected result appends the first k pairs to that prefix.
For skip_separators p may be any scalar boundary (also every recursive
skip); for scan_end p is between the first byte of a known nonempty
run, exclusive, and its first separator lead or EOF, inclusive, so
p can be a continuation byte. Its reference takes the minimum separator
lead >=p, defaulting to size. For next_token, p is a collection entry,
and the result is the first pair and its resume, or None if N=0.
For tokenize all valid Mesh Strings are in domain: over the byte limit
the result is the exact Err; otherwise the reference preserves the three
source fields and emits all N pairs at p=0.

## Structural obligations for actual checking

The conditional equivalences on these domains require checked binding
of the real `ParserRuntime.Cursor.ScanInput`, `MatchTokens.Token` and
`MatchTokens.TextBody` declarations and their field layouts, plus
Bytes/String/List/Option/Result/tuple/struct semantics, closure application,
finite range/filter enumeration and recursive-function reasoning.
Do not substitute lookalike nominal definitions or a scalar-only proxy.
The domain above and inline law comments are not machine-checked premises;
M17 must admit and check the reachable-domain equality or corresponding
theorems. Keep the full result obligations in the active root unless an
actual checker diagnostic permits a new unsupported obligation to move
to the qualified pending mechanism under D20.

The structural argument to check is that W agrees with the retained
table at every reached byte position; skipping a positive width preserves
scalar boundaries and strictly advances, and a nonseparator scan advances
one byte until a delimiter or EOF. Thus every Some has
p <= start < stop <= resume <= size, and None corresponds to an exhausted
suffix. No token consumes zero bytes. Each complete separator is consumed
at most once by either scan (bounded lookahead is not a cursor advance).
The new cursor always agrees with the independent r above. A block
decreases its remaining budget by one and preserves its ordered prefix.
Splitting b>32 into floor(b/2) and the remainder gives positive strictly
smaller budgets; taking these successive prefixes, starting the second
at the returned cursor, equals taking the first min(b,N) pairs. The
zero-budget/EOF cases preserve the result, and EOF early exit discards
only unused budget. At p=0 each of the N distinct nonempty spans consumes
at least one byte, hence b=size never truncates the output. This proves
the stated composition obligation at the source-argument level, not
that a compiler has verified it or performed tail-call lowering.

The direct named ordinary regression file exercises the actual compiled
tokenize call path, including all separator scalar classes, nearby
nonseparators, multibyte continuation bytes, early exhaustion, block/tree
ordering, and exact raw source/capture offsets. A separate boundary-size
regression file exercises the cap and valid full-size records and still
needs ordinary hosted execution, as does the complete existing matcher
suite. No qualification is inferred from the supplemental small-record
release-compiler runs.

## Exact D19 pin investigation (2026-12-02)

The real nominal context imports are now explicit in each provisional law;
the target, signature, expected expression and intended domain are unchanged.
The original inventory on `26acb0a0` failed E0069 for unknown `ScanInput`.
With `context from ParserRuntime.Cursor import ScanInput` it instead failed
V0101: only the target's own same-package nominal declarations were
supported. `ScanInput` is defined in the parser dependency, not in
`MatchTokens`. At that pin, retaining all seven laws in the active root
was required: the binding refusal was not V0003. The later actual
`749fab8e` verdicts, not this historical refusal or the upstream fixture,
justify their narrowly scoped pending classification. Track the remaining
reachable-domain model support through
[Bind M17 #41](https://github.com/snowdamiz/bind/issues/41). Do not introduce
a lookalike nominal carrier, remove the context, or treat V0101 as unsupported.

The new `exact_literal_group` guard law binds and verifies in a disposable
copy with only that obligation (native checked; digest
`ad9c0665e60cf1101b4e69fa7eb4aab0e44cb49d4e742fcbfc1dced717023e77`).
The separately admitted rank law received an actual V0003 model-boundary
diagnostic and is retained in [laws-pending](../laws-pending/README.md).
Neither isolated result qualifies the real matcher inventory.
