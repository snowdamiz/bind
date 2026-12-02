# Object-store proof obligations (D20 / M17)

The scalar admission and ASCII byte rules are in the active `laws/` root.
The executable candidates here require String, Bytes, Lists, maps, record or
String-error Result support. These are the documented domain gaps in
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41), not observed
unsupported results from this checkout (no compiler is available here).
The parent must qualify them on the exact recorded candidate Mesh compiler
and move supported laws into `laws/`. These files are **unqualified
candidates**, not evidence of unsupported status. Only a genuine
unsupported diagnostic permits a law to remain pending. A falsification
or checker error is not an unsupported-domain verdict. No formerly active
law was moved.

| Law file | Actual function(s) and intended obligation |
| --- | --- |
| `signing.law` | `encode_byte`, `uri_encode`, `compare_text`, `compare_parameters`, `canonical_query`: encode the UTF-8 byte sequence with the exact unreserved alphabet, preserve slash only in path mode, sort by encoded name then encoded value without dropping duplicates or empty values. |
| `listing.law` | `tag_value`, `percent_byte`, `decoded_hex`, `decode_key`, `parse_parts`, `parse_list_page`: require the supported response envelope, unique required tags, URL encoding, Boolean truncation, matching parsed count, and ordered decoding of Contents (including duplicates). Preserve the first error; require two hex digits, decode once, handle form-style spaces and retain invalid UTF-8 rejection. |
| `pages.law` | `acknowledged_key_visible`, `terminal_page`: singleton key equality for immediate visibility, additionally no truncation for closure. |
| `requests.law` | `validate_store_configuration`, `object_path`, `valid_metadata`, `conditional_header`: existing host/TLS/bucket/region/access-ID admission, 1–1024 key bytes without standalone dot components, unique lowercase x-amz-meta-* names absent from the carried set with nonempty unreserved values, and exact create-only or quoted ETag headers. |
| `slots.law` | `next_index`, `valid_write_id`, `slot_key`, `signed_metadata`, `required_header`, `slot_metadata`: no signed overflow, exact nonempty ASCII write IDs, 19-digit fixed-width keys, ordered identity fields, header presence, 64 hex digest characters, data/closed/retired kinds, and marker empty SHA-256 plus exact zero content length. |

The R1 P2 follow-up adds 12 executable candidates replacing the prose-only
obligations. In particular, the metadata law uses literal byte alphabets
and counts names in the full list instead of repeating the recursive
validator. The page law maps each Contents to its decoding result and
collects those results in order without calling the production
`parse_parts`. The parser remains a restricted delimiter-based reader for
the supported ListObjectsV2 response dialect, not a general XML validator.
The laws do not extend that contract. Native hex, UTF-8, crypto and map
operations may require additional checker support; no verdict about that
support has been obtained here.

The production configuration and conditional-header checks are factored
into pure functions used by the original request paths. Slot identity
decoding takes the existing response header map; HTTP calls still use the
same request construction and marker rules. The named
[`pure_decisions.test.mpl`](../tests/pure_decisions.test.mpl) cases call the
actual pure functions with ordinary in-memory synthetic headers, XML and
keys, without an HTTP client. Existing regressions and the fixed signature
vector remain unchanged.

HTTP, wall/monotonic time, signing-key lifetime and store state are effects,
not proofs of a pure model; native crypto operations need their own
qualification. The historical fixed
synthetic signature vector and named Mesh regressions are kept. The bounded
hosted MinIO fixture exercises real signed basic requests, actual list-after
visibility, and exact GET bytes; it does not validate terminal stream
settlement. Conditional request reconciliation, persistent cursor and
retirement effects require the separate stream-fence/loader integration
gate. None of these tests or laws have been compiled in this checkout.
