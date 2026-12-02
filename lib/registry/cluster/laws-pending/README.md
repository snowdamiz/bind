# Cluster laws awaiting exact compiler classification (D20 / M17)

The active root contains the admission and nonempty-token scalar decisions
actually invoked by the production registry path. The new candidate laws in
this directory use String, Bytes, collection, Result and custom token domains
tracked by [M17 #41](https://github.com/snowdamiz/bind/issues/41).
The current implementation workspace lacks Mesh; the status here is a
documented domain gap, **not** an observed checker verdict. The parent must
classify each concrete file with the recorded toolchain (including the
pending-law gate), move supported laws into `laws/` and treat falsification,
unexpected rejection or a checker crash as a failure to investigate, not as
permission to leave a law pending. No previously active law is disabled.

- `sequence.law`: the exact positive canonical UInt64 decimal input predicate
  used before the database transaction. The reference uses decimal limbs
  small enough for signed Int.
- `job-spec.law`: the actual serialized Jobs spec (including its canonical
  request identity and explicit worker/argument uniqueness selection).
- `codec.law`: the actual persisted token-kind encoding and inverse,
  including rejection of unknown names.

The structural codec obligation follows from the enum vocabulary (all eleven
names distinct and exhaustive), `encode_pattern` mapping each token in input
order to its tag, text and adjacency, and `decode_pattern` visiting every
array index exactly once. For a well-formed encoded pattern, decode therefore
returns the ordered projection of `classify_identifier` applied to the input
tokens, including the legacy literal-to-identifier conversion. Any failed
required JSON field read, token tag or type propagates Err via `?`; a malformed
pattern is not silently converted into a new shape. Under the SQL route
migration's positive token-count constraint, `restore_patterns` inductively
restores one candidate per row in creation order, preserving its ordinal's
association with the persisted signature. The restored miner's matching and
generalization obligations remain in `lib/miner`.

Compiled regressions in `tests/decisions.test.mpl` exercise these decisions
and the codec. The PostgreSQL gate also calls the real observation and
admission functions through the compiled driver and checks the persisted
effects, including the shared byte-safe sample-prefix implementation.
