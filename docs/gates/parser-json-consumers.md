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

## R3 independent-review hold: shortest binary64 tie and strict private results

Pre-edit candidate: `955e292bcca39fc7203be6d2e3495678bbd4371b`.
The R3 reviewer confirmed both earlier SQL consumer corrections but found
a pseudonym identity difference for shortest decimal ties and an ordinary
Python equality false positive in the private fixture evaluator.

### Incumbent hash/string representation, not a new numerical policy

For the finite binary64 pattern `430c6bf526340002`, the exact value is
`1000000000000000.25`. Rust 1.99 Debug (the pinned Mesh formatting path)
emits `1000000000000000.3`, while Node 26 String (and the reviewed
ClickHouse Dragonbox tie rule) emits `1000000000000000.2`. With the
existing bind-fixture keys, the double-HMAC tags are respectively
`59ed39ee1cb0b538` and `3881af75bc0111f7`. Negative magnitude ties
have the same difference before restoring sign. No global Mesh formatter,
hash keys, tag protocol, exact integer hash or JSON lexical string cast
changes. The correction is only at the SQL finite binary64 text boundary
used by typed float string casts and scalar hash input.

Let `d > 0` be the normalized positive Dragonbox shortest decimal
significand (at most 17 digits; strip insignificant leading/trailing
zeros), and let `k = point - len(d)` be its decimal scale. An even
`d` can be the even lower candidate; its midpoint to the next candidate
is exactly `(2d+1) * 10^k / 2`. Only when the actual magnitude equals
that midpoint do we increment `d` by one for Mesh's incumbent
away-from-zero tie choice. If the upper even candidate was already chosen,
the actual magnitude is *below* it, not at the midpoint above it.
No nearby value, non-tie candidate or exact lower decimal is corrected.

Write the finite magnitude as `m * 2^e2` from the bits: the mantissa
`m` is the fraction plus the hidden bit for normals; `e2` is
biasedExponent−1075 for normals or −1074 for subnormals. The midpoint's
odd numerator is `O = 2d + 1`. For `k >= 0` it is represented by
`O * 5^k * 2^(k-1)`. For `k < 0` it is dyadic only if
`5^(-k)` divides `O`; the dyad is then
`(O / 5^(-k)) * 2^(k-1)`.

The midpoint has an odd dyadic significand. Set `t = k-1-e2`.
It must be in 0..52 (the nonzero 53-bit mantissa cannot contain more
than 52 factors of two). With `q = m >> t`, require exact reconstruction
`q << t == m`. The remaining equality is checked by quotient and
remainder, **without multiplying potentially large integers**:

* `k >= 0`: `q % P == 0 && q / P == O`.
* `k < 0`: `O % P == 0 && O / P == q`.
* `P = 5^abs(k)` from the exact UInt64 table. For positive `k),
  `5^23 > 2^53-1`; the odd binary64 mantissa cannot include that
  factor. For negative `k`, `5^25 > 2*10^17-1 >= O`; it cannot
  divide this positive numerator. Thus only `-24 <= k <= 22` matters.
  `O <= 2*10^17-1`, the largest table value is `5^24`,
  and reconstructed mantissas are < 2^53, so all operations fit UInt64.

The SQL expression bounds each table index and shift **before** it can
be evaluated, irrespective of ClickHouse short-circuit settings:
`abs(clamp(k,-24,22))+1` is always 1..25, divisor always nonzero,
`clamp(t,0,52)` always a valid shift, and parsing the first 17 digit
characters keeps the eager `2*d+1` bounded. The validity predicates
separately require a finite exponent, nonzero even significand and valid
unclamped shift/scale. For a correction, the lower significand ends
in an even digit, so adding one ends in an odd digit, cannot increase
the digit count (a maximum all-nines significand is odd), and cannot
produce a trailing zero. The decimal point/exponent window therefore
stays unchanged. The existing renderer handles ordinary shortest
notation carries and maps both signs of zero to "0".

**Host evidence, not SQL qualification.** The coordinator supplied a
Rust 1.99 -O / Node 26 diagnostic of 115,335 distinct finite binary64
patterns (seed 613021, input SHA256
`a4e407cfcaf7cf57ed49500f11e50fb890f057b14017cebdbed41a9ce090d2f7`):
2,126 differences after exponent-window normalization, all corrected by
the exact lower-even midpoint predicate, zero remaining disagreements.
Here, a separate tiny Rust 1.99 `Debug` executable and Node 26 String
were run for the 20 new binary64 fixture patterns; all expected
canonical strings matched Rust and the SQL quotient/shift *model*
applied to Node's shortest decimal (five corrections). The model used
the literal SQL power table and independently checked exact equality
against Python Fraction for 23,200 generated midpoint/neighbor/sign
checks across scales -30..27 (seed 613021); zero differences. Temporary
host probe source and binary were removed. None of these executes a
ClickHouse expression or compiled Mesh. The actual SQL Dragonbox text,
parser binary64 decoding and eager evaluation still need hosted tests.

### Private fixture comparison and controls

The private evaluator now delegates to the same strict
`compare_match_results` as the differential harness, with strict error
codes. This rejects nested bool/number substitutions in JSON, malformed
bool and timestamp values, malformed result envelopes, changed diagnostic
codes, and imprecise JSON numeric values while allowing exact JSON
numeric equivalence (Decimal and int where appropriate). The SQL row
adapter accepts only boolean or 0/1 integer match flags, and only
canonical integer/string projections for timestamp/int; it cannot
truncate decimal timestamp values or convert true to 1. Four historical
unmatched expectations had an irrelevant fields placeholder even though
the former evaluator always ignored fields on no-match. To preserve
all 451 exact source fixture objects, only those four named historical
expectations are projected to the canonical `{"matched": false}`;
all actual results and all new expectations undergo the strict envelope
validator. No fixture ID is skipped.

71 new appended SQL fixture cases (393 field projections: 25 object,
25 args, 21 text) cover typed float cast-to-string/hash, direct structured
numeric and JSON-wrapped hash, independent bit patterns and lexical
casts, positive and negative ties, already-upper ties, neighbors,
three further decimal scales, subnormal/underflow/signed zero,
notation carries, float extremes, exact integer hashing, and direct
unwrapped timestamp success/fraction/overflow versus explicit Unix
diagnostics. Mesh regression tests pin canonical strings and independent
HMAC constants using the existing test context and preserve JSON lexemes.

Offline checks: all 451 earlier fixture objects unchanged as the exact
prefix, all 522 IDs unique, all supported fixtures' expectations
self-checked against the strict evaluator, all 777 pinned public
expectations self-checked. The private option/comparison tests (8 passed)
include explicit examples which **pass** former ordinary equality and
**fail** strict comparison; the 35 existing differential tests passed.

### Residual re-entry gaps and gate status (not policy decisions)

The R3 tie correction does not select a cross-runtime JSON or timestamp
domain, and does not change conversion after an unrelated intermediate
typed value. In particular:

* `cast(json) -> cast(string) -> final int` on numeric 1 can use Mesh's
  StringValue strict integer parser after a transform, while SQL and TS
  reject implicit typed-string-to-int. Conversely, a deliberate second
  numeric cast is valid.
* `cast(json) -> cast(float) -> final timestamp` on 1 produces FloatValue
  in Mesh; default_timestamp has no FloatValue branch. SQL bps_to_time
  likewise lacks float acceptance. The pinned TS final timestamp branch
  accepts integral floats. `cast(json) -> cast(float) -> cast(bool)`
  on 1 also differs: Mesh bool_value lacks FloatValue, SQL/TS accept
  exact float 0/1. `cast(json) -> cast(int) -> final bool` differs
  because Mesh accepts IntValue(0/1) while SQL/TS require explicit bool
  conversion.
* `cast(float) -> cast(json)` is a separate representation boundary:
  Mesh json_value uses `String.from(n)` (Rust Debug), not its canonical
  string/hash renderer, whereas SQL bps_to_json uses `toString(n)`.
  The observed .25 midpoint above establishes different host shortest
  decimal texts (.3 versus .2). Consequently subsequent explicit
  `cast(string)` of these JSON values has a source-confirmed divergence,
  not something to hide by comparing rounded numeric values. This patch
  deliberately leaves the JSON producer/lexical-cast contract unchanged.
* The timestamp/enum re-entry and direct-hole differences in the earlier
  matrix remain as documented. Public TS and reference changes are a
  separate coordinated task; retain the incumbent canonical pseudonym
  behavior rather than independently choosing a new tie rule. The #45
  factor/timestamp/storage decisions remain open and unchanged.

Require fresh independent review of this actual candidate, hosted current
Mesh/SQL compiled tests/fixtures and normal/GC-stress conformance,
strict differential controls and historical seeds, a real 3600-second
run, and all current applicable checks. No full build or runtime
qualification was run locally, and the public placement/correction work
was not modified here.

## Landed public scalar correction and remaining re-entry questions

The earlier source matrices are historical snapshots at the old
`f8d3365` public pin. Bind-OSS #10 now actually landed at
`72ecfb1734357b3b77696bfd4b8a8f43304a185d`; the public correction
adds JSON numeric final timestamp/bool dispatch, finite numeric and
boolean JSON scalar hash dispatch, incumbent shortest binary64 text,
observable JSON numeric spellings and binary64 unit arithmetic.
The exact merged tree has 933 public golden vectors; current public
hosted evidence and the new consumer pin are in
[parser-core-relocation.md](parser-core-relocation.md).

The following different intermediate-kind routes remain independent
of those corrected JSON consumers. Source inspection of the landed
TS implementation and the retained Mesh/SQL implementation identifies
these differences; they are not waived and were not newly executed
as compiled cross-runtime probes here:

- Explicit `cast(json) -> cast(string) -> final int` on 1: Mesh
  may re-enter its implicit numeric parser for StringValue, unlike
  SQL and TS's typed-string prohibition.
- `cast(json) -> cast(float) -> final timestamp` on integral 1:
  TS accepts integral floats; Mesh and SQL do not have that branch.
- `cast(json) -> cast(float) -> cast(bool)` on binary64 1 and
  `cast(json) -> cast(int) -> final bool` on 1: the typed float/bool
  cast and typed int/bool finalization differ between Mesh and
  SQL/TS respectively.
- `cast(float) -> cast(json) -> cast(string)`: producer-specific
  spelling still matters even though the scalar hash/string consumer
  now preserves incumbent tie behavior. Mesh uses Rust Debug when
  constructing a JSON number from a float; SQL uses ClickHouse
  `toString`; the observed .25 midpoint still distinguishes them.
  The landed TS scalar correction preserves original numeric spelling
  where observed but does not make newly produced float JSON text Rust
  Debug. Do not mask structural exact JSON or explicit lexical
  differences with binary64 rounding.
- Timestamp-to-numeric/JSON and enum-to-JSON re-entry, and the other
  historical typed-hole distinctions, remain separately tracked
  source differences until independently qualified.

The #45 proposals on unsafe scale factors, timestamp domain/storage
range and numerical policy are unchanged. These separate re-entry
questions do not waive any disagreement in the current strict gates,
nor imply arbitrary domain tightening or broad coercions.
