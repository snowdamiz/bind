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
