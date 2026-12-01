# Object-store proof obligations (D20 / M17)

The scalar admission and ASCII byte rules are in the active `laws/` root.
The executable candidates here require String, Bytes, Lists, record or
String-error Result support. These are the documented domain gaps in
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41), not observed
unsupported results from this checkout (no compiler is available here).
The parent must qualify them on the exact recorded candidate Mesh compiler
and move supported laws into `laws/`. A falsification or checker error is
not an unsupported-domain verdict. No formerly active law was moved.

| Law file | Actual function(s) and intended obligation |
| --- | --- |
| `signing.law` | `uri_encode`, `compare_text`, `compare_parameters`, `canonical_query`: encode the UTF-8 byte sequence with the exact unreserved alphabet, preserve slash only in path mode, sort by encoded name then encoded value without dropping duplicates or empty values. |
| `listing.law` | `percent_byte`, `decode_key`: require two hex digits, decode exactly once, handle form-style spaces and reject invalid UTF-8. Native hex and UTF-8 operations themselves are outside the SMT model. |
| `pages.law` | `acknowledged_key_visible`, `terminal_page`: singleton key equality for immediate visibility, additionally no truncation for closure. |
| `slots.law` | `next_index`, `valid_write_id`, `slot_key`: no signed overflow, exact nonempty ASCII write IDs, and the 19-digit fixed-width key (through Int64 maximum). |

Additional structural/foreign-function obligations, not executed theorems:

- `encode_byte`: for every byte reachable from `Bytes.to_list` (0–255),
  produce exactly the character or the three ASCII percent-escape characters
  prescribed by the `uri_encode` reference. The whole-string law additionally
  requires concatenation in input byte order.
- `tag_value`, `decoded_hex`, `parse_parts`, `parse_list_page`: within the
  supported ListObjectsV2 response dialect (URL-encoded keys, unprefixed
  element names, well-formed S3 XML), extract a unique requested tag, take
  each escaped byte plus the remaining raw bytes exactly once, and preserve
  Contents order by appending each decoded Key. A successful result requires
  EncodingType=url, a Boolean IsTruncated and a KeyCount equal to the number
  of contents; reject missing/conflicting tags, malformed escapes and
  invalid UTF-8 according to the historical parser. This restricted parser
  is not a general XML validator. The named test cases cover positive and
  negative fixtures; malformed responses outside that dialect need further
  qualification before broadening the parser contract.
- `object_path`: for a constructed store and UTF-8 key, require 1–1024
  bytes, reject standalone dot components, otherwise concatenate the
  bucket path, slash and unchanged key. `valid_metadata`: accept exactly
  unique, nonempty lower-case x-amz-meta-* names not already in the carried
  set, with nonempty unreserved values; each recursive step adds precisely
  that name. `signed_metadata` produces exactly the three named fields and
  their supplied values. The host, bucket, region, conditional tag and
  metadata checks in HTTP construction must preserve these preconditions.
- `required_header`, `slot_metadata`: a successful identity extraction
  requires the three named fields, a valid write ID, 64 hex digest
  characters and one of data/closed/retired. Markers additionally require
  the SHA-256 of empty bytes and exactly zero content length.

HTTP and native crypto calls, wall/monotonic time, secret destruction and
store state are effects, not proofs of a pure model. The historical fixed
synthetic signature vector and named Mesh regressions are kept. The bounded
hosted MinIO fixture exercises real signed basic requests, actual list-after
visibility, and exact GET bytes; it does not validate terminal stream
settlement. Conditional request reconciliation, persistent cursor and
retirement effects require the separate stream-fence/loader integration
gate. None of these tests or laws have been compiled in this checkout.
