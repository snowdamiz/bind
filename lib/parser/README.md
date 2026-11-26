# Bind parser runtime

Add `bind-parser` as a Mesh path dependency. Import `decode_spec` and `run_record`
from `Parser`, and `default_context` from `ParserRuntime.Transform`. The pinned
Mesh compiler also needs an explicit `from RecordJson import JsonValue` in the
consumer entry module so it can lay out the JSON variant in a field result.

Compile each schema-validated spec once and reuse the returned `ParserSpec`.
Use `run_record` for a decoded `RawRecord` or `run` for a `ParserInput`.
A successful match returns one result per declared field. A missing binding,
type conversion failure, redaction marker, and dropped field have distinct
result variants.

Text inputs allow up to 65,536 UTF-8 bytes. Structured inputs use the compact
JSON size of the object body or of `[strings, args]`. The execution context
supplies the UTC year for yearless syslog timestamps and optional project
keys for the two-stage HMAC transform.

## Text and redaction semantics

- Word, integer, float, hex, and IP holes end at the first occurrence of an
  immediately following literal. The capture must be a complete lexeme.
  Adjacent holes use the lexer boundary without retrying earlier captures.
  UUID, time, quoted, and JSON holes use their own grammar. An `until` hole
  stops at the first following literal, and `rest` captures the remainder.
- Redaction applies to complete recognized values. A token can fill any hole
  class. The parser recognizes the closed redaction catalog. A known kind
  with 16 lowercase hex digits is a final pseudonym. Incoming scrub tokens
  bypass field transforms. A string field preserves a final pseudonym
  unchanged. Other fields report it as redacted.
- The gateway finalizes inner-edge tags before durable storage. If an
  inner-edge tag reaches the parser, the field has redacted status with the
  fixed marker `<redacted>`. A tag that the parser generates during `hash`
  continues through later transforms, including explicit `drop` or `mask`.
  Stage-3 integration owns PII-class policy defaults. An explicit `hash`
  without a label uses the field's PII class, defaulting to `hash` for
  fields without a class.
- Both quote styles accept an escaped apostrophe alongside JSON escapes.
  Time holes accept `+0100` and `+01:00` as equivalent UTC offsets.
  `parse_time` with `unix_s` scales decimal seconds to milliseconds and
  truncates sub-millisecond digits toward zero.

## Compiler qualification

Run local checks at `--opt-level 0`. Both the 422-vector corpus and the
456-vector corpus passed at level 0 with `meshc 0.1.8` from Mesh commit
`61f423a8a32eff8ab929df84c10411b17e5ff088`. At level 2, macOS builds failed
or aborted on several suites. The affected suites varied by build.

`MESH_GC_STRESS=1` reproduces incorrect results in level 0 builds from the
same pin. A nested sum can store a live string pointer at an offset the
collector skips. Registry-backed production parsing requires a compiler
with the alignment fix and a repeat of the loader checks on that pin.

## Run the focused checks

Run the tests and build the separate consumer with the pinned compiler.
[Mesh source revision](https://github.com/snowdamiz/mesh-lang/tree/61f423a8a32eff8ab929df84c10411b17e5ff088)

```sh
meshc test lib/parser
mkdir -p .build
meshc build lib/parser/tests/consumer --opt-level 0 --output .build/parser-consumer-check
.build/parser-consumer-check
```

## Run a conformance suite

Build the vector runner and pass it a suite JSON file from
`bind-oss/spec/vectors`.

```sh
meshc build lib/parser --opt-level 0 --output .build/bind-parser-vectors
.build/bind-parser-vectors "$suite" .build/parser-results.json
diff -u \
  <(jq -S '{schema_version, suite, results: [.vectors[] | {id, result: .expected}]}' "$suite") \
  <(jq -S . .build/parser-results.json)
```

The runner writes decimal strings for integers, 16 hexadecimal digits for
binary64 values, and Unix milliseconds for timestamps.
