# Object-store proof obligations (D20 / M17)

The scalar admission and ASCII byte rules remain in the active `laws/`
root. The requirements below preserve the recovered PR #23 target set.
The compiler at Mesh `26acb0a048f590ed79d419cdee3caa04f71e621c`
can bind ordinary String, Result, list, map and same-module nominal types;
its native proof model does not yet support these signatures. See
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41).

| Law file | Actual function(s) and obligation | Exact-pin disposition |
| --- | --- | --- |
| `signing.law` | `encode_byte`, `uri_encode`, `compare_text`, `compare_parameters`, `canonical_query`: exact ASCII pass-through, UTF-8 escapes, byte ordering and preservation of duplicate and empty query parameters. | Five inventoried, target-specific V0003 |
| `listing.law` | `tag_value`, `percent_byte`, `decoded_hex`, `decode_key`, `parse_parts`, `parse_list_page`: supported response envelope, tags, URL decoding, ordered keys, count, truncation and first error. | Six inventoried, target-specific V0003 |
| `pages.law` | `acknowledged_key_visible`, `terminal_page`: singleton key equality; closure additionally requires no truncation. | Two inventoried, target-specific V0003 |
| `configuration.law` | `validate_store_configuration`: host/TLS, bucket, region and access-ID admission. | One inventoried, target-specific V0003 |
| `slots.law` | `next_index`, `valid_write_id`, `slot_key`, `required_header`, `slot_metadata`: overflow bound, write ID, fixed-width key, identity fields and marker constraints. | Five inventoried, target-specific V0003 |
| `object_path.law` | `object_path`: key byte bounds, no standalone dot components, literal key retention. | **Blocked V0101:** actual ObjectStore contains cross-module SigningScope. |
| `requests.law` | `valid_metadata`: unique lowercase x-amz-meta-* names absent from the carried set with nonempty unreserved values. | **Blocked V0101:** actual SigningHeader is declared by SigV4, not ObjectStore. |
| `request_conditions.law` | `conditional_header`: exact create-only or quoted ETag headers. | **Blocked V0101:** actual SigningHeader is declared by SigV4, not ObjectStore. |
| `slot_signed_metadata.law` | `signed_metadata`: fixed ordered identity header triple, with unchanged input values. | **Blocked V0101:** actual SigningHeader is declared by SigV4, not StreamFence. |

Each binding blocker retains its real target, signature and independent
reference. These four obligations are **not qualified unsupported laws**:
the strict pending gate must remain red. Mesh context binding currently
admits only the target module's own nominal declarations, so neither
renaming a context import nor introducing a substitute record is a valid
fix. Extend M17 semantic admission to the actual cross-module declarations
before requalifying them.

The listing and signing references use local function expressions for
their existing independent reference algorithms. Target imports do not
make the production functions or other laws callable in a law body.
The slot-identity law similarly uses the independent header-presence
reference. No implementation or active law moved, and the reference
conditions, first-error order and output shape were retained.

The named [pure decision tests](../tests/pure_decisions.test.mpl) and
[object-store regressions](../tests/objectstore.test.mpl) still execute
the production functions. The parser is a restricted delimiter-based
reader for the supported ListObjectsV2 response dialect, not a general
XML validator. HTTP, wall/monotonic time, signing-key lifetime and store
state remain effects. The bounded hosted MinIO smoke does not validate
terminal stream settlement. The stream-fence/loader integration and real
US R2 gate require separate evidence. See the
[qualification report](../../../docs/gates/objectstore.md).
