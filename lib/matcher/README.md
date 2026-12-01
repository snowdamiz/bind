# Text template matcher

The prefix tree implements the text route in [plan section 6](../../docs/plan/06-ingest-storage.md#prefix-tree).

## API

- `Matcher.empty_trie()` creates an empty trie.
- `Matcher.add_template(trie, id, steps)` returns an updated trie as a
  `Result`. Each `Step.Literal` contains a literal segment. Each
  `Step.Wildcard` contains a `HoleClass` from `HoleClasses`.
- `Matcher.match_body(trie, body)` returns `Ok(Some(match))` for a complete
  match, `Ok(None)` for a miss, or `Err` for an oversized body.
- `Match.captures` follows the template's hole order. Each capture has its
  original `text` and half-open UTF-8 byte offsets `[start, stop)`.

## Token boundaries

Literals and bodies split on Unicode whitespace, commas, and equals signs.
Literals compare case-sensitively. A separator within a literal requires a
token boundary, as does a separator written between a literal and a hole.
A literal that touches a hole can also match inside a token, as in
`user:<word>` or `<int>ms`. Matches start at the first token and consume the
last token.

`Word` consumes one token or stops at a joined literal. A word beginning
with a recognized redaction token can extend past that token, as in
`<ip>:8080`. The first possible joined boundary is after the complete
redaction token. A recognized redaction token can fill a typed hole at a
token boundary or before a matching joined literal.
Template boundaries inside an inner-edge redaction tag remain a separate
public corpus conformance case.

For `Integer`, `Decimal`, `Hex`, and `Ip`, each joined literal edge bounds
its own scalar capture. The matcher tests the first occurrence that fits
the literal's token boundaries and requires the entire preceding span to
be valid for the class. Searches are limited to the scalar's lexical reach
and check at most one prefix per edge. A literal ending a token can only
match its suffix, as in `192.0.2.1.` with an `Ip` hole followed by `.`.

`Time` accepts common ISO 8601 forms, syslog timestamps, and Apache
timestamps. `Quoted` and `JsonValue` can consume multiple tokens. Quoted
captures include their quotes and escapes.

`Until` requires a following literal and looks for it within zero to eight
tokens. Its capture preserves separators between the consumed tokens.
`Rest` must be final. It captures from the current byte position after
skipping any token separators through the end of the body.

The body limit is 65,536 UTF-8 bytes. A template must have between 1 and 128
steps after literal tokenization.

## Selection order

1. The complete match with the most literal tokens wins.
2. At equal literal counts, a terminal at the end of the input wins over an
   empty `Rest` from the same node. At an edge, choose the literal first,
   followed by `Uuid`, `Ip`, `Time`, `Quoted`, `JsonValue`, `Integer`,
   `Decimal`, `Hex`, `Word`, `Until`, then `Rest`.
3. When one wildcard edge admits several spans, the earliest end that leads
   to a complete match wins among equal literal counts. `Time` tries the
   longest timestamp first.
4. When two literal edges start at the same byte, the longer literal wins
   among equal literal counts. The lowest template ID resolves ties between
   equivalent paths.

`meshc test lib/matcher` runs the matcher tests. The [compiled resolver
fixture](../registry/resolution/README.md#compiled-fixture) checks routing
and capture spans through the record resolver. The [loader benchmark
gate](../../docs/gates/loader.md) uses a separate matcher, so it provides
no throughput measurement for this trie.
