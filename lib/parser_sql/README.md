# §5 ClickHouse parser compiler

`compile_parser_sql` in `ParserSql` takes schema-validated ParserSpec JSON.
It returns expressions for one ClickHouse query, with one match flag and a
nullable typed value, status, and detail for each field. A text `json` hole,
including one in an object message pattern, returns `unsupported_json_hole`.
Structured JSON fields and the `cast` to `json` remain supported.

## Use the generated expressions

Add `bind-parser-sql` as a Mesh path dependency. Combine `with_sql` with a
caller-owned `parser_input` CTE, select the match and field expressions, and
use `from_sql` for the SELECT source. Define these input columns in the CTE.

| Column | ClickHouse type | Value |
| --- | --- | --- |
| `parser_kind` | `String` | `text`, `object`, or `args` |
| `parser_body` | `String` | Raw text for `text`, or encoded JSON for `object` |
| `parser_args` | `String` | Encoded JSON array for `args` |
| `parser_strings` | `Array(String)` | Literal parts of the SDK template for `args` |
| `parser_year` | `Int64` | UTC reference year for logs with yearless timestamps |
| `parser_has_hash_keys` | `Bool` | Whether both project HMAC keys are available |

Bind `spec_hex` as the String parameter `bind_parser_spec`. If `uses_hash`
is true, also bind `bind_parser_edge` and `bind_parser_server` as
hex-encoded String parameters. Use empty strings and set
`parser_has_hash_keys` to false when keys are absent. Use ClickHouse's default
`enable_global_with_statement=1` so the expressions can use the helpers in
the outer WITH clause.

Read field projections for matched rows. Timestamps are Unix milliseconds
in `Int64`. JSON values use a String containing encoded JSON. Other
projections use the corresponding `String`, `Int64`, `Float64`, or
`Bool` type. A field without a value has SQL NULL. Its status identifies a
missing value, drop, mask, or parse error. The detail holds the mask marker
or parse error code.

## Hash labels and replay

Incoming final pseudonyms and mask tokens use the catalog in [section 14](../../docs/plan/14-privacy-security-compliance.md).
The SQL parser masks any capture that overlaps an unfinalized inner-edge tag
with `<redacted>` and preserves the original match boundaries. The inner-edge
check covers every schema-valid hash label. It also checks decoded quoted
captures, JSON casts, and selected structured values.

Within a transform pipeline, each generated hash carries its identity through
an unchanged string cast, `lower`, or another `hash`. Text produced by other
transforms goes through the normal HMAC step when it reaches `hash`.
`hash` uses canonical base-10 text for integers produced by `cast`.

The public schema allows custom `hash.kind` and `mask.kind` labels. On replay,
SQL treats final pseudonyms and mask tokens with custom labels as ordinary
text.

## Check conformance on local ClickHouse

Point the test fixture to a loopback ClickHouse server. The fixture compiles
the specs in Mesh and executes read-only SELECT queries. Without suite
arguments, it runs the focused ClickHouse fixtures. Both modes require
the absolute `BIND_OSS_CHECKOUT` root at the exact revision in
[public-pin.json](../../evals/parser-diff/public-pin.json), because the
strict comparator is shared from that checkout. Pass the pinned public
`spec/vectors/suites` directory to include the shared goldens.

```sh
export BIND_OSS_CHECKOUT=/absolute/path/to/bind-oss
python3 -B lib/parser_sql/tests/clickhouse/verify.py \
  --meshc "$MESHC" --url "$TEST_CLICKHOUSE_URL" \
  "$BIND_OSS_CHECKOUT/spec/vectors/suites"
```

When using a local Mesh compiler with an adjacent runtime archive, export
`MESH_RT_LIB_PATH` with the path to `libmesh_rt.a`.

The fixture defaults to four parallel queries and a 15-second server time
budget. On a smaller hosted test runner, use `--workers 1 --query-timeout 60`
to avoid temporary query-queue contention. These flags affect only this
isolated correctness fixture; application query limits are unchanged.
