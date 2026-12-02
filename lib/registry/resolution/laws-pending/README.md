# Pending Mesh law obligations (T2.2.2 / M17)

[Section 17](../../../../docs/plan/17-testing-evaluation.md#mesh-laws-check-every-pure-decision-and-tests-still-run)
requires laws or proofs for pure decisions and compiled regression tests.
The configured `../laws/` root states result laws for the actual
`RouteKeys.sdk_arity_matches` and `Resolve.edge_version_allowed` scalar
predicates called by the resolver.

The documented automatic result-law model accepts Int/Bool arguments and
results; the pending definitions here use String, Bytes and lists. They
target the **integrated** resolver's real functions and keys, not the
standalone alternative's un-hashed keys or different route contracts.
They use the upstream [result-law syntax and private imports](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/website/docs/docs/laws-and-proofs/index.md#run-the-retry-law).
Result-law expected bodies are type-checked in isolation (see
[`bind_law`](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/meshc/src/verify.rs));
composing arbitrary nominal constructors and imported private functions is
not an established workflow.

With the D19 candidate Mesh pin
`768c8edf54514d732982a986853ab7a8d55eeb86`, the checked-in
`scripts/ci/check-pending-laws.py` gate classified all four executable
result laws in `keys.law` as **qualified-unsupported**: inventory exited 0,
verification exited 1, and each target reported V0003 (`law-unsupported`)
for its non-Int/Bool signature. No pending law was verified or falsified.
The FNV reference's tuple expression required a local binding to avoid
parsing it as part of the preceding multiplication; the formula and golden
keys are unchanged. Both active scalar laws verified and independently
replayed. All regressions remain in `../tests/`, and the historical executable
remains in `../fixtures/`. See the
[local qualification receipt](../../../../docs/gates/resolver-routes.md).

## Concrete pending result laws

| Function in `keys.law` | Required result |
| --- | --- |
| `string_array` | Compact ordered JSON string array, preserving string escaping and every literal boundary. |
| `compare_keys` | Three-way lexical comparison of raw UTF-8 keys; the first differing byte wins, or the shorter prefix sorts first. |
| `same_literals` | Equality of the full ordered literal lists, not equality of their hashes. |
| `sdk_literal_hash` | FNV-1a 64 with the standard offset basis and prime over UTF-8 compact JSON; exactly 16 lowercase hex digits. The reference uses two unsigned 32-bit limbs and does not rely on signed overflow. |

## Further proof obligations on the actual integrated functions

These are semantic obligations, not executed proofs or substitute scalar
models. Nominal records, maps, recursive functions, external crypto and
matcher/parser composition need an appropriate checker/proof workflow.

| Actual functions | Required law/theorem and preconditions |
| --- | --- |
| `xor_byte`, `hex_word` | For two unsigned bytes and initial weight 1, compute byte XOR. For a nonnegative 32-bit word and eight digits, prepend its fixed-width lowercase hex representation to the supplied suffix. |
| `object_paths`, `object_shape_signature` | For finite decoded members, choose the last occurrence of each key, sort visible keys lexically, append one JSON-encoded component path per key and recurse into objects only, parent before children. Arrays/scalars are leaves; dotted names are single components. SHA-256 is over the compact JSON array of those path arrays. Reordering distinct keys or changing values without changing visible paths preserves the signature; repeated keys are governed by their last values. No claim of cryptographic injectivity. |
| `matches_wire_type`, `validate_fields` | Given a named issued version's rules and decoded field map: reject unknown names, any unfinalized inner-edge tag in a field name or anywhere in its value (even overwritten nested members), and incompatible wire types. The wire predicate alone admits recognized tokens; the inner-tag guard must run before it. For remaining fields require a successful typed parse without transforms, then the successful current privacy parse when transforms exist; neither failure may be hidden by Drop/Mask. Return precisely the resulting FieldResult for each supplied field: absent fields remain absent, null is Missing, finalized tokens retain parser semantics, and ordinary values receive current privacy transforms. Integral/finite bounds are those of the existing parser. |
| `edge_route`, `sdk_route`, `plan_route` | Given a segment-validated record and correctly compiled project bundle: reject mismatched project/global pin. Edge is terminal and must select only its own service, named template and exact issued eligible version. SDK is next and terminal, rejects invalid arity, checks full literal equality after a hash hit and otherwise returns the hash and original literals for registration. Call-site restriction precedes object shape and prefix matching; RestrictedMiss goes to the miner, NoCallsite allows normal body routing, MatchError is not a miss. Other body kinds mine. |
| `index_paths`, `candidates_at_suffix`, `located_candidates`, `matches_column`, `from_symbol` | With commit-local unique whole-component suffixes and supplied aliases, select the longest matching suffix for the known release's commit (default only if release is unknown). A missing known commit does not select the default. Normalize backslashes as before. Restrict to containing spans and apply a reported column on the start line; consult the same-file symbol only if no span contains the line. |
| `unique_site`, `match_text`, `match_object`, `resolve_callsite` | Match only the selected candidates, preserve original typed matcher captures/errors; object matching compares the exact signature and picks the lowest matching numeric ID. The returned site ID is Some only when the matching template's candidate site IDs agree. It is not independent location identity. A selected span with column or skeleton miss is RestrictedMiss, not an unrestricted match. |
| `route_name`, `count_route` | The seven historical labels are distinct (including SDK registration); a successful plan increments exactly its label by one and leaves other entries unchanged when counts fit Int. For an initially empty project map, the sum is the number of successful plans counted. Typed errors are not plans. |

The tests exercise scalar boundaries, the actual route predicates, canonical
keys and wide objects, edge validation and FieldResult semantics; the
executable checks route precedence, call-site release/spans, captures and
`records_by_route`. These examples are not universal proofs.

Tracked follow-up: [Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
On the pinned compiler, qualify the concrete pending definitions in an
isolated run including the pending root only for that run; extend the
checker/proof workflow for unmet obligations. Move only qualified laws to
the ordinary root. A falsification on valid input, a crash or a previously
passing law's regression is a defect to diagnose, not a reason to hide an
active law in this directory.
