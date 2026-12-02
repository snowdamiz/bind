# T2.1.6 typed JSON consumer audit (restart)

## Premise and contract

Premise: every consumer of a typed JSON result accounts for the permitted
number, boolean, string, object, array and null source kinds, without turning
serialized JSON into general-purpose text or silently rounding exact numbers.

Source audit before edits: Bind `087c044b0eec699b633be4a6975e9c264c784532`,
recorded Mesh `749fab8e1137305258015af2b7b7a27632bf06e3`, public Bind-OSS
`f8d3365e17a8e351a13a3b29a2a47741c43fe463` (read by Git object, not
the working copies). Plan §5 lists nine transforms and seven field types;
§17 requires independent expected values, exact encodings and no lost
vectors. The public common schema permits all five cast targets and does
not restrict valid transform sequences. Neither section defines a general
JSON-to-text coercion, permits arbitrary numeric rounding, or closes the
open numerical domains.

## Before-edit source dispatch

Read Mesh `lib/parser/parser_runtime/transform.mpl` (capture dispatch,
convert, apply_transform, hashed, transform_fields); SQL
`lib/parser_sql/parser_sql.mpl`, `parser_sql/{values,time,json}_sql.mpl`;
public `runtime-ts/src/transforms.ts` (numericJsonScalar,
applySingleTransform, finalizeFieldType, evaluateFieldValue),
`spec/scripts/validate-vectors.mjs` and `spec/vectors/README.md`.

In this table, N is a JSON number **after cast(json)**, B a JSON boolean,
S a JSON string, O an object, A an array, Z JSON null. "Reject" refers to
the consumer, not a match failure. All six are legitimate JSON values; a
missing structured path/argument or a structured input null is instead
terminal Missing and does not reach any transform. Direct structured
strings are typed strings, not JSON-tagged strings.

| Consumer | Mesh | SQL before | Pinned public TS |
| --- | --- | --- | --- |
| cast(string) | N exact lexeme; B/S/O/A/Z JSON serialization | Same via bps_cast_string | Same via stringifyVectorJson |
| cast(int) | N exact Int64; others cast_failed | Same | Same via numericJsonScalar |
| cast(float) | N binary64; others cast_failed | Same | Same |
| cast(bool) | N exactly 0/1; others cast_failed | Same | Same |
| cast(json), including repetition | All six unchanged | Same | Same |
| scale mul/div | N binary64; others type_mismatch | Same (R1) | Same |
| unit identity/mul/div/ratio | N binary64; others type_mismatch | Same (R1) | Same on JSON lane; direct typed number has additional exact-int optimization |
| parse_time unix_s | N decimal seconds, truncate to milliseconds | Same (R1) | Same |
| parse_time unix_ms/us/ns | N exact Int64 before division | Same (R1) | Same |
| parse_time auto/iso8601/rfc3339/rfc2822/syslog/apache | All reject; invalid_time | Same | Same normalized invalid_time |
| lower | All reject; type_mismatch | Same | Same |
| enum_map (even with fallback) | All reject; type_mismatch | Same | Same |
| hash | N finite canonical binary64 text, B true/false; S/O/A/Z reject | **All reject** | **All reject** (no JSON dispatch) |
| mask(ip_prefix) | All reject; invalid_ip | Same | Same |
| mask(token), drop | All terminal | Same | Same |
| final string / enum | All reject | Same | Same |
| final int / float | N exact Int64 / binary64 respectively; others reject | Same | Same |
| final bool | N exactly 0/1; others reject | Same | **All reject** (no JSON dispatch) |
| final timestamp | N exact Int64 ms; others reject | **All reject** (no JSON dispatch) | **All reject** (no JSON dispatch) |
| final json | All six unchanged | Same | Same |

The premise is false. SQL's compiler allowed the JSON tag to survive
cast(json) without consistently applying its existing numeric-lane adapter
at every permitted consumer. Hash cannot reuse explicit string coercion:
JSON containers, null and quoted strings must still be rejected.

There is also a concrete **cross-repo discrepancy**: Mesh uses JsonField
both for extracted exact numeric values and JSON-typed results, whereas public
TS distinguishes decimal from json. TS rejects N/B after cast(json) in hash
and N after cast(json) in implicit timestamp/bool, even within the safe
integer domain. TS direct decimal hash uses the original lexeme; Mesh's
existing `structured_scalar_hashes` test pins canonical finite binary64
hash text (4.2e1 -> 42, -0.0 -> 0, exponent windows). SQL's direct number
hash used the lexeme too. Public reference hash uses value-type dispatch,
not consistently the pipeline kind; its final timestamp requires a
timestamp-producing transform. These are source-confirmed, not executed
cross-runtime results. Preserving existing private witnesses and the
public pin precludes declaring full parity for these routes. Do not resolve
the cross-repo contract by weakening comparison, deleting previous fixtures,
or moving disputed behavior into the fuzzer exclusions.

### Re-entry and direct controls

* N -> cast(int)/cast(float) -> downstream consumers uses the result's new
  typed kind. N -> cast(json) -> cast(json) remains a JSON number.
* B -> cast(json) is distinct from a direct structured bool (which can be
  cast to int/bool); the wrapped bool cannot take numeric/bool conversion.
* S -> cast(json) must parse the original typed string; once JSON-tagged,
  even a JSON string containing a number, timestamp or IP is nonnumeric and
  nontext. An explicit cast(string) emits its quoted JSON representation,
  not an unquoted string. Direct typed text can enter explicit numeric,
  hash, calendar, IP and enum/lower transforms under their own rules.
* N input is initially a structured number in SQL and decimal in TS.
  Mesh disallows direct numeric final bool via structured_field; explicit
  bool cast is separate. Direct numeric final timestamp is already supported
  in all runtime paths, but not in the public reference (open decision).
  Explicit Unix integer conversion maps integer failures to invalid_time;
  implicit numeric timestamp preserves integer conversion diagnostics in Mesh.
* Explicit time outputs TimestampValue; re-entry into int/float/json and
  typed float -> final timestamp have additional existing TS/Mesh differences
  outside JSON consumer dispatch. No change to their domains in this patch.
* Generated hash tokens retain identity through repeat hash and are redacted
  on non-string final types; incoming redaction and missing short-circuit
  the pipeline before consumers.

The #45 safe-integer-factor and timestamp/storage-domain proposals are
unchanged. Test successful timestamp values only inside the portable range,
and preserve existing exact integer overflow and invalid-time diagnostics.

For comparison, raw typed values and result kinds have the following
dispatch (M = Mesh, C = ClickHouse SQL, T = pinned TS). This is a source
audit, not a proposal to implicitly convert them all:

| Consumer | Text hole (rest/word) | Structured typed string | Direct bool | Direct exact number | Post-transform int/float | Post-transform timestamp |
| --- | --- | --- | --- | --- | --- | --- |
| cast(string) | keep text | keep text | true/false | exact decimal lexeme | decimal / canonical float | decimal ms |
| cast(int) | strict int | strict int | 0/1 | exact Int64 | exact integer only | T accepts, M/C reject |
| cast(float) | strict float | strict float | reject | binary64 | binary64 | T accepts, M/C reject |
| cast(bool) | bool lexemes | bool lexemes | keep | exact 0/1 | T/C accept 0/1; M rejects float | reject |
| cast(json) | parse JSON | parse JSON | wrap bool | wrap exact number | wrap numeric kind | T accepts, M/C reject |
| scale / unit | numeric text | numeric text | reject | binary64 (T direct unit/int optimization) | binary64 | T accepts, M/C reject |
| parse_time (Unix) | strict epoch text | strict epoch text | reject | exact decimal or Int64 per format | epoch conversion | T accepts, M/C reject |
| parse_time (calendar) | calendar text | calendar text | reject | reject | reject | reject |
| lower / enum_map | text | text | reject | reject | reject | reject |
| hash | original text | original text | true/false | M canonical; before C / T lexical | decimal/canonical float | decimal ms |
| mask(ip_prefix) | parse IP | parse IP | reject | reject | reject | reject |
| mask(token), drop | terminal | terminal | terminal | terminal | terminal | terminal |
| final string / enum | text | text | reject | reject | reject | reject |
| final int / float | strict number | reject without cast | reject | exact Int64/binary64 | exact Int64/binary64 | T accepts, M/C reject |
| final bool | text bool | reject without cast | keep | reject | M integer 0/1, C/T reject | reject |
| final timestamp | calendar | reject without explicit parse | reject | exact integral ms | M/C only int; T also integral float | keep |
| final json | M/C string; T parses hole text | JSON string | JSON bool | exact JSON number | JSON number | T accepts, M/C reject |

Text holes with numeric classes have additional preserved raw-lexeme and
range checks; their prior witnesses remain intact. Typed string/enum re-entry
also has existing differences: Mesh's StringValue may re-enter implicit
numeric/time conversion after a transform where SQL/TS retain a typed-string
rejection; enum_map produces EnumValue in Mesh but string in TS, and Mesh
rejects subsequent cast(json) on EnumValue while SQL/TS support it. These
are independent of the two SQL JSON consumer gaps. They must not be silently
called three-way parity or used to replace the existing regression vectors.

## Patch and independent controls

* Final timestamp compilation uses the existing exact JSON-number adapter,
  then relabels successful Int64 results rather than discarding their errors.
  Explicit Unix conversion keeps the separate invalid_time diagnostic.
* Hash has a consumer-specific scalar adapter. It accepts only whole JSON
  number tokens and booleans; never unquotes JSON strings or hashes serialized
  containers/null. The ordinary exact number/string casting paths do not
  change. Number hashing follows the existing Mesh finite-binary64 canonical
  text convention; SQL float-to-string uses the same fixed/scientific windows
  and formats negative zero as zero. Generated token identity and key checks
  remain on the existing path.
* The SQL fixture matrix adds **163** cases (**932** field projections):
  55 object, 55 args, 53 text, covering final field types, exact/repeated
  conversion, both R2 witnesses, scalar hash input vs explicit JSON text,
  all calendar format refusals, prior error distinctions, missing keys,
  typed text and raw null controls, zero/exponent/fraction/overflow, and
  numeric hash text at notation boundaries. The R1 scale/unit/Unix and
  earlier numeric-cast controls remain unchanged. New compiled Mesh
  regression tests independently pin the positive hash tags and timestamp
  results and their negative controls.
* Offline fixture enumeration compared all 288 old fixture objects against
  `git show 087c044:lib/parser_sql/tests/clickhouse/verify.py`; the old
  objects and order were identical, the combined 451 IDs unique, and every
  new field projection had an expected result. This is test-data validation
  only, not ClickHouse or Mesh execution.

The local Python differential-harness suite (35 tests) and SQL fixture
option suite (3 tests) passed at source-edit time. No Mesh build, ClickHouse
query, packed TS runner, hosted workflow, proof replay or full-duration fuzz
was run here. The existing protected comparisons, duration selector, vector
generation, seeds, public source pin, and law roots were not edited.

**Required next evidence:** fresh independent review; exact-candidate
hosted Mesh/SQL conformance including these cases, Mesh compiled tests and
GC stress, all current required checks, and a strict hosted 3600-second
differential run. Independently coordinate the public runtime/reference
disagreements above; a passing current corpus by itself would not resolve
them. The public generator/comparer placement is a separate coordinator
task. This is not a completed T2.1.6 gate.
