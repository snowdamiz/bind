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
The compiler is unavailable in this recovery checkout, so the law has not
been qualified here. Exercise it with the pinned compiler and M17 checker
support before moving it to the active root. A falsification or checker
defect is not a reason to hide an active law.

The new `meshc test lib/parser` regression cases exercise the compiled
parser's explicit integer-unit formats, before-division overflow and
underflow, successful negative truncation and ordinary int/implicit
timestamp error behavior. They are not universal proofs.
