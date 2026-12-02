# Drain pending laws (D20 / M17)

The scalar UTF-8 whitespace decision and the three anchored-fit evidence decisions have active laws. These obligations
use String/Bytes, custom token and fit types, Options and Lists, domains
tracked by [M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
They are new obligations, not formerly passing laws. The original recovery
preceded an exact compiler run. On
`768c8edf54514d732982a986853ab7a8d55eeb86`, `sample.law` reports a
target-specific V0003 for its String input/result. The original legacy
nominal result laws in `patterns.law` and `timestamps.law` fail to
inventory (E0069 unknown Token, Fit or Input); they are unresolved
contracts, **not qualified unsupported laws**. The same-token equality
requirement is now stated as a named logic theorem using the actual
compiled predicate and all Token fields. See the [local qualification
receipt](../../../docs/gates/miner-drain.md) for its actual diagnostic.
The pending gate must fail for unresolved contracts until their bindings
are repaired and verified or return a genuine target-specific V0003.
No active law has been moved.

On the branch-only return pin `6a530dbb9161ad08a8b14068e32e781cfa8b8989`
(run 46918862628), the old `patterns.law` failed inventory with V0101
(private helper imports require a single law without premises), and
`timestamps.law` failed E0069 (unknown type Input). The original six
pattern bodies are now in independent files with explicitly selected public
nominal context; the timestamp body selects the real direct-dependency
`Redact.Lexer.Input`. These are source-only binding corrections, not new
checker verdicts. The private helpers in `fit.law` remain exact same-owner
private functions. The expected bodies in `tokenize-with-masking.law`,
`apply-fit.law` and `routes-for.law` still call their original public
helpers; the pinned result-law binder does not admit public helper
imports. This requires upstream authority support, not a visibility
change, a rewritten body, or a V0003 classification. See the gate
receipt for the exact diagnostics and remaining admission constraints.

## Concrete pending result laws

| File | Actual function(s) and required result |
| --- | --- |
| [token-identity.law](token-identity.law) | `same_token_fields`: both outcomes of the actual `same_token` on any kind, text and adjacency combination. |
| [first-route.law](first-route.law), [prefer.law](prefer.law), [fit.law](fit.law), [apply-fit.law](apply-fit.law), [routes-for.law](routes-for.law) | `first_route`, `prefer`, `fit`, `apply_fit`, `routes_for`: route identity, lexicographic tie-break, fit precedence and monotonic pattern generalization. `apply_fit` assumes a candidate returned by `fit` for those same inputs, not an arbitrary forged Fit. |
| [tokenize-with-masking.law](tokenize-with-masking.law) | `tokenize_with_masking`: on a UTF-8 String, either mask setting, and a successful `tokenize_spanned`, the untraced result is exactly the ordered token projection; every span must satisfy `0 <= start < stop <= byte_length(body)` and every consecutive pair `previous.stop <= next.start`. Both slices and gaps must decode as UTF-8. Each gap (including leading, trailing and the empty-trace case) consists only of White_Space scalars, so every non-whitespace byte is covered exactly once. Literal text equals the original slice, mask-off emits only literals, and adjacency matches the observed byte gaps. The reference returns None on any invalid range/gap, so a successful projection of an invalid trace violates the law. Rejected traces are covered by the separate scanner obligation below. |
| [timestamps.law](timestamps.law) | `bracketed_apache_end`: from a constructed lexer Input and valid scalar-boundary offset, choose the end of a complete bracketed Apache lexical timestamp with the permitted following boundary, or return the input offset. The reference examines the entire suffix, rather than choosing the implementation's fixed-width window. |
| [sample.law](sample.law) | `sample_prefix`: longest UTF-8-decodable original prefix no longer than 512 bytes. |

## Structural and scan obligations

The following are explicit additional proof obligations on the production
functions, not executed theorems. For internal lexer obligations, assume
`source = input(body)`: its raw bytes, byte list and size are the same
UTF-8 sequence of a valid String, and size is at most 4,096. The public
entry points admit any valid UTF-8 String, including inputs beyond the
configured limits that they must reject. Entry offsets lie on scalar
boundaries in `[0, size]`; recursive byte-search cursors may traverse
individual bytes inside a scalar, but emitted endpoints must be scalar
boundaries. Collection indices, recursion limits and carried accumulators
are those reachable from the public entry point.

| Actual functions | Required law/theorem and preconditions |
| --- | --- |
| `space_width`, `skip_space`, `separator`, `word_end` | Return the width of exactly the Unicode White_Space prefix, skip its maximal complete-scalar run, and treat only comma and equals as separators. From a scalar boundary, ordinary word scanning stops at the first whitespace or separator, a terminal colon, a colon after an ASCII letter or underscore immediately followed by an ASCII decimal candidate (digit, signed digit, signed or unsigned dot-digit), or the source end. The normal lexer still decides whether the candidate is a complete Number. |
| `container_end`, `json_end` | Given a recognized opening bracket/brace and reachable stack, balance nested containers, respect quoted/escaped content and the configured nesting limit. A successful JSON candidate ends just after its matching close and parses as JSON; malformed containers do not produce a JsonValue span. |
| `timestamp_end`, `ordinary`, `classify_identifier`, `next_token` | Each successful class decision covers the exact accepted substring (the bracketed branch is specified above). Preserve the existing lexical precedence and joins. From a non-whitespace token start below size, `next_token` advances to a valid scalar boundary strictly greater than start and no greater than size, including the literal fallback. An unrecognized bracketed label is not a Time token. |
| `scan`, `tokenize_spanned` | At the initial call, cursor is 0 and the reversed accumulator is empty. For a recursive call, its reversed accumulator describes the already-scanned prefix: ordered, disjoint, positive-width, scalar-aligned ranges ending at the cursor, with only complete White_Space gaps. Each step skips only such whitespace, emits one valid token span, and advances the cursor strictly; on successful completion the remaining tail contains only whitespace. This gives the byte coverage and ordering property for the full result, including whitespace-only bodies. Reject exactly the body-byte cap or the attempt to emit a 129th token; masking changes kind/text only, never offsets, adjacency or the rejection decision. |
| `observe_traced` | Given reachable online Miner state with an observation counter that can be incremented without Int overflow, and valid UTF-8 body and scope, when the scope is within 4,096 bytes and the tokenization succeeds, the trace is exactly that tokenization and the cluster assignment receives precisely its ordered tokens. A scope/body/token-cap rejection emits None and a fresh, unretained singleton with count 1. |
| `slots`, `shared_edge`, `fits_span`, `apply_fit` | Given valid token lists and indices, and recursive counters/edges reachable from `fit`, consume compatible fixed-width slots without treating delimiter changes or a literal between two recognized values as another value. An otherwise compatible fixed-width message differing only in its final word requires either a preceding delimiter or at least two matched literal positions and a recognized or established value elsewhere. A single matched literal and a masked field are not sufficient evidence to absorb the terminal literal. A successful span has nonempty middle regions on both sides, preserves matching terminal anchors and respects assignment boundaries. Require three matched anchors and two literal words, except for the terminal free-text case with an explicit colon/equals boundary where two matched words suffice. Headless spans always have singleton gaps; require three literal words unless the existing slot is an established value and the incoming slot has an actual lexical class, in which case require two. Applying only the returned Fit aligns fixed prefix slots from the left and fixed suffix slots from the right, preserves exact slots or generalizes disagreements, never narrows a previously generalized slot/span. |
| `preserves_gap`, `aligned_edge`, `fits_existing_span`, `fits_anchored_slot`, `span_candidate` | A retained span has exactly one variable-width region; a compatible re-observation aligns all existing fixed slots without changing them. A new fit cannot move an existing span, retain it outside the gap, or consume a protected separator. A nonterminal span cannot widen an existing fixed wildcard across a newly disagreeing literal. The additional fixed wildcard is admitted only in the same head route with independent literal evidence: between a leading and following word before a shared terminal delimiter, or at a right-aligned final value preceded by two matching literal words with a matching leading word. The selected gap must still satisfy the ordinary span width, adjacency and assignment restrictions. The extra-slot, headless and terminal-slot evidence decisions are checked by scalar active laws; this does not prove the collection alignment obligations. |
| `routes_for`, `candidates`, `remove_routes`, `add_routes`, `best_match` | Given a reachable live Miner with consistent entries and branches, route keys retain their scoped length prefix and candidate IDs are the duplicate-free union of matching head/tail branches. Pick the best eligible Fit by the stated ordering. Insertions/removals maintain the route-to-live-entry relation and delete empty branches; each live online entry has at most two route references. |

The offset result law is in addition to, not a replacement for, the
inductive scanner obligation. Equality of token lists alone neither
proves byte coverage nor character-boundary correctness.

The compiled regressions in `tests/miner.test.mpl` exercise class masking,
including complete bracketed Apache dates, malformed candidates and exact
mask-on/off spans; fixed-width and variable-width fit, tie-breaks,
eviction/routes, byte-range coverage and sample bounds. They remain
necessary with or without proofs and require the hosted toolchain.
