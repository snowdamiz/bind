# Publication laws pending M17 (D20)

These are actual law specifications over the production decision functions;
they are outside the active `law_roots = ["laws"]` because their domains
require the checker extensions tracked by
[Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
No verifier run was possible locally, so these are unqualified obligations,
not newly observed verifier diagnostics. The new `compare_projection`,
`compare_sql` and `read_draft` candidates remain in
[`laws/`](../laws/README.md) until a checker run classifies them; a missing
compiler is not an unsupported-law verdict.

- `typed_results.law`: exact decimal normalization, confidence range,
  structural JSON equality, typed embedded expectations and SQL value
  encoding. The obligation uses String/regex, the recursive `JsonValue` sum,
  lists of tuples, Float64 helpers and String-error results.
- `gate.law`: strict JSON-hole refusal tag, target identity, all-tests
  first-failure ordering and duplicate-member rejection. These require
  String, recursive JSON and the compiled parser/context/result domains.

`tests/publication.test.mpl` exercises the same production functions without
databases, including exact Int64 numbers and strings, signed zero,
structural decimal equality, malformed documents, second-test failure, both
real compiler JSON-hole refusal paths, and mismatch in non-success field
status/detail. These tests are not universal proofs and are also pending
a pinned native run.

Qualify these obligations with the pinned checker, extend Mesh under M17
as needed, and move supported obligations to the active root. A
falsification or checker crash is not grounds for suppressing an active law.
