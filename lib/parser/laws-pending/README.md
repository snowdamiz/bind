# Pending parser law (D20 / M17)

`unix_integer.law` states the executable error-normalization contract for
explicit `parse_time` with `unix_ms`, `unix_us` and `unix_ns`. It relates
the helper to the existing integer conversion: all accepted inputs retain
their exact Int64 value and all conversion failures become `invalid_time`.
The callers divide only after this check succeeds. Implicit timestamp
conversion, explicit integer casts, and the accepted numeric domain are
unchanged.

This obligation requires a custom `FieldValue` sum (including String, Float
and JSON) and a result with a String error. The pending root is excluded
from the normal verifier by `law_roots = ["laws"]`. Tracked under
[Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
On 2026-12-02, the recorded compiler
`f8050490b4c5729505fa6028deaa2dd2607fb789` rejected its isolated law
inventory with E0069 (unknown type `FieldValue`). The result-law binder
does not populate the expected-function type environment with the imported
production declarations. This is a failed gate, **not** an unsupported-model
verdict. Exercise the unchanged obligation with M17 checked-context support
before moving it to the active root. A falsification or checker defect is
not a reason to hide an active law.

The new `meshc test lib/parser` regression cases exercise the compiled
parser's explicit integer-unit formats, before-division overflow and
underflow, successful negative truncation and ordinary int/implicit
timestamp error behavior. They are not universal proofs.

## Numeric cursor (D20 / M17)

`number_end.law` independently specifies the longest grammar-valid integer or
float prefix inside the scanner's byte bound, including the required digit
after a decimal point. Its domain is a source built by `scan_input` with valid
byte bounds. It requires `ScanInput` (Bytes and List<Int>) and String/Regex
support, tracked by the same [M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
The exact-pin isolated inventory fails with E0069 (unknown type
`ScanInput`). It cannot reach the native verifier's model admission. The cursor
and parser regressions in `tests/section5.test.mpl` cover the historical
`bind-t216-v3` index 88 case, bounded and adjacent holes, exponent and leading-dot
acceptance, and numeric conversion diagnostics. No active law has been moved.

## Exact Unix seconds (D20 / M17)

`seconds_milliseconds.law` states the exact-decimal grammar and leading-dot
normalization contract: malformed input is rejected, and inserting a zero
before a valid leading decimal point (after an optional sign) must not alter
the truncating Int64 result or overflow diagnostic. Its reference reuses
the unchanged whole-part arithmetic, rather than proving that arithmetic.
The obligation needs String, Regex and String-error Result support under the
same [M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
The exact-pin isolated inventory fails with E0004 (undefined
`decimal_integer`), despite the law's private import. The compiled
helper and parser regressions in `tests/section5.test.mpl` cover exact
sub-millisecond truncation, leading-dot exponent notation, malformed input,
and both Int64 endpoints and their overflows. No active law was moved.

## Candidate pin `768c8edf` (2026-12-02)

All three files still fail isolated inventory with the same errors. In
isolated experiments, explicit context imports of `ScanInput` and `FieldValue`
fail with V0101 because only Int, Bool and tuple fields are supported. These
are failed gates, not unsupported-model verdicts; M17 #41 remains the blocker.

## Candidate pin `26acb0a0` (2026-12-02)

The #78 contextual semantic-admission change permits the actual checked
`ScanInput` context to bind. An ordinary `from` import did not populate
the expected result-law environment. A context-only attempt still failed
E0004 on the production `slice` helper, so `number_end.law` now inlines
that helper's exact operation (slice the same raw bytes, then decode UTF-8).
The independently enumerated grammar-prefix reference and its byte bounds
are unchanged. The isolated inventory now succeeds; the actual native
verifier reports V0003 for the checked `ScanInput.bytes : List<Int>`
field. The pending gate qualifies this one obligation as unsupported,
not verified.

The remaining inventories still fail:

- `seconds_milliseconds.law`: E0004, undefined `decimal_integer` despite
  its private import. The genuine normalization/arithmetic reference
  remains unchanged; checked helper binding is not available.
- `unix_integer.law`: explicitly selecting checked `FieldValue` exposes
  V0101, inadmissible `FloatValue.0 : Float`. Neither the original
  integer-conversion reference nor the Unix error normalization is
  removed. Context binding must also support its full checked layout.

These are failures, not unsupported-model verdicts. No active law was
demoted or requirement waived. The original 42 compiled parser
regressions and four JSON source-kind regressions pass normally and
with `MESH_GC_STRESS=1` on this pin. See the exact raw receipts in
`.build/pr47-source-kind-d19-26acb0-receipts/` in the local worktree.

## Lexer extent obligations (T2.1.3, Mesh `49be1d66`)

The six independently authored extent laws below bound their respective
lexer targets on the recorded Mesh pin. Their isolated inventories
succeeded; native verdicts were unverified with only V0003 for checked
`ParserRuntime.Cursor.ScanInput.bytes : List<Int>`. They are unsupported,
not proved, and stay outside `law_roots` under
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41).

| Class | Law | Compiled ordinary regression |
| --- | --- | --- |
| UUID | `uuid_end.law` | `ordinary_hole_lexers.test.mpl` |
| Hex | `hex_end.law` | `ordinary_hole_lexers.test.mpl` |
| IP | `ip_hole_end.law` | `ordinary_ip_capture.test.mpl` |
| Time | `time_hole_end.law` | `ordinary_time_capture.test.mpl` |
| Quoted | `quoted_end.law` | `ordinary_quoted_capture.test.mpl` |
| JSON | `json_end.law` | `ordinary_json_capture.test.mpl` |

Earlier IP and time inventories failed with P0201; the original JSON
inventory failed with E0004. Those failures are not unsupported-model
verdicts. The corresponding mechanically corrected authored laws each
subsequently bound and received the target-specific V0003. The unchanged
ordinary capture regressions passed on this pin; they do not prove the
laws. See [the bounded qualification report](../../../docs/gates/parser-lexer-extents.md).

The existing three parser obligations are unchanged.

## Word, Until and Rest obligations (T2.1.3, Mesh `49be1d66`)

Each law targets a private production function extracted from the existing
scanner. The isolated inventories bound the exact target signatures. The
native verifier returned only the target-specific V0003 below, so these
laws remain unsupported, not proved, under [M17 issue #41](https://github.com/snowdamiz/bind/issues/41).

| Class | Law | Unsupported checked type | Ordinary compiled regression |
| --- | --- | --- | --- |
| Word | `word_end.law` | `ScanInput.bytes : List<Int>` | `ordinary_word_capture.test.mpl` |
| Until | `until_capture.law` | `Option<(String, ScanInput)>` | `ordinary_until_capture.test.mpl` |
| Rest | `rest_capture.law` | `Result<(Int, ParserCapture), String>` | `ordinary_rest_capture.test.mpl` |

The new ordinary regressions check the actual dispatcher, including bounded
and unbounded Word, the first following literal, and empty and nonempty
Until and Rest captures. T2.1.3 remains open; full cross-runtime golden-vector
qualification is outside this partial change.
