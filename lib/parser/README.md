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

## Run the focused checks

Run the tests and build the separate consumer with the compiler from
[Bind's Mesh pin](../../docs/mesh-pin.md).

```sh
meshc test lib/parser
mkdir -p .build
meshc build lib/parser/tests/consumer --output .build/parser-consumer-check
.build/parser-consumer-check
```

## Run a conformance suite

Build the vector runner and pass it a suite JSON file from
`bind-oss/spec/vectors`.

```sh
meshc build lib/parser --output .build/bind-parser-vectors
.build/bind-parser-vectors "$suite" .build/parser-results.json
diff -u \
  <(jq -S '{schema_version, suite, results: [.vectors[] | {id, result: .expected}]}' "$suite") \
  <(jq -S . .build/parser-results.json)
```

The runner writes decimal strings for integers, 16 hexadecimal digits for
binary64 values, and Unix milliseconds for timestamps.

All 422 vectors in the shared corpus passed with the pinned compiler's default
settings. With `--opt-level 2`, the pin changed timestamp and schema version
values, rejected a JSON number, and returned field errors on some large inputs.
Build this package with the default settings until the optimizer is qualified.
The conformance run uses the same inputs for both builds.
