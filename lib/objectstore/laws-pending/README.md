# Object-store proof obligations (D20 / M17)

The scalar admission and ASCII byte rules remain in the active `laws/`
root. The requirements below preserve the recovered PR #23 target set.
The exact source-built Mesh compiler at
`749fab8e1137305258015af2b7b7a27632bf06e3` binds all 23 targets in
this package, including the real cross-module nominal types. Its native
proof model does not yet support their signatures. See
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41).

| Law file | Actual function(s) and obligation | Exact-pin disposition |
| --- | --- | --- |
| `signing.law` | `encode_byte`, `uri_encode`, `compare_text`, `compare_parameters`, `canonical_query`: exact ASCII pass-through, UTF-8 escapes, byte ordering and preservation of duplicate and empty query parameters. | Five inventoried, target-specific V0003 |
| `listing.law` | `tag_value`, `percent_byte`, `decoded_hex`, `decode_key`, `parse_parts`, `parse_list_page`: supported response envelope, tags, URL decoding, ordered keys, count, truncation and first error. | Six inventoried, target-specific V0003 |
| `pages.law` | `acknowledged_key_visible`, `terminal_page`: singleton key equality; closure additionally requires no truncation. | Two inventoried, target-specific V0003 |
| `configuration.law` | `validate_store_configuration`: host/TLS, bucket, region and access-ID admission. | One inventoried, target-specific V0003 |
| `slots.law` | `next_index`, `valid_write_id`, `slot_key`, `required_header`, `slot_metadata`: overflow bound, write ID, fixed-width key, identity fields and marker constraints. | Five inventoried, target-specific V0003 |
| `object_path.law` | `object_path`: key byte bounds, no standalone dot components, literal key retention. | One inventoried, target-specific V0003 (String); real SigV4.SigningScope selected |
| `requests.law` | `valid_metadata`: unique lowercase x-amz-meta-* names absent from the carried set with nonempty unreserved values. | One inventoried, target-specific V0003; real SigV4.SigningHeader selected |
| `request_conditions.law` | `conditional_header`: exact create-only or quoted ETag headers. | One inventoried, target-specific V0003; real SigV4.SigningHeader selected |
| `slot_signed_metadata.law` | `signed_metadata`: fixed ordered identity header triple, with unchanged input values. | One inventoried, target-specific V0003; real SigV4.SigningHeader selected |

On the previous Mesh pin `26acb0a048f590ed79d419cdee3caa04f71e621c`,
the last four targets failed inventory with V0101; see the historical
receipts in the gate report. On the new pin, all four inventory against
their real signatures and return unique, target-specific V0003
diagnostics. The `object_path` law explicitly selects the actual
`SigV4.SigningScope` field type; the three SigningHeader laws retain
their original explicit selection. No body, API, or requirement was
removed or substituted.

For Bind source `56a50714fb7832bb1d076a543dc6b45371497b6e` on staged
base `c82a79e9dfe72861ca04f2e261ecc6eb6068fd53`, the strict gate
qualified all 51 pending targets (25 for PR #23, 26 inherited) with
matching V0003 diagnostics after validated inventory. All 63 active laws
verified natively, preserving all 56 trusted requirements and the seven
PR #23 active requirements. These are local exact-pin receipts, not
hosted qualification or live acceptance. No pending target verified for
promotion; M17 proof-model support remains outstanding.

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
