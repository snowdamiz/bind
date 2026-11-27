# mesh-treesitter

Bind's single-file extractor exports `Bindings.Treesitter.scan_file(language :: String, source :: Bytes) -> Bytes!String`. Pass UTF-8 source and one of the tags below. The function returns one compact UTF-8 JSON `FileFacts` object on success. The content hash and repo-relative path belong to the caller. [Code analysis plan](../../docs/plan/04-code-analysis.md#parsing-runs-in-a-job-attempt-so-a-parser-crash-costs-one-retry)

| Tag | Grammar |
| --- | --- |
| `ts` | TypeScript from `tree-sitter-typescript` 0.23.2 |
| `tsx` | TSX from `tree-sitter-typescript` 0.23.2 |
| `js`, `jsx` | JavaScript and JSX from `tree-sitter-javascript` 0.25.0 |
| `swift` | Swift from `tree-sitter-swift` 0.7.3 |

Cargo checks the grammar crate hashes in `Cargo.lock`. Each grammar crate supplies its generated C parser and external scanner. The tree-sitter runtime is 0.26.13.

## FileFacts versions

Facts appear in syntax tree preorder. Indices into `declarations` are zero-based and local to one response. Syntax values carry the grammar node `kind`, exact `text`, and a `span`. Each span starts at `start_byte` and ends before `end_byte`. Lines and UTF-8 byte columns are one-based at both endpoints. Optional values use JSON null.

| Field | Content |
| --- | --- |
| `extractor_version`, `language` | Extractor version 2 for Swift, version 1 for the other languages, and the input language tag. |
| `has_syntax_errors` | The grammar reported an error or inserted a missing token. The response contains the facts the parser recovered. |
| `declarations` | Declaration kind, name, span, enclosing declaration index, parameters, and initializer. A parameter has raw syntax, a name or binding pattern, an explicit Swift label when present, and a default expression when present. |
| `imports`, `exports` | Raw module statements and their source expressions when available. Includes ES module syntax, dynamic `import`, syntactic CommonJS `require` and exports, and Swift imports and re-exports. |
| `string_constants` | A declaration index and its string-bearing initializer. Includes JS and TS `const`, Swift `let`, and Swift enum raw values. The value is a source expression. |
| `calls` | Raw callee, span, enclosing declaration index, and ordered arguments with labels and value expressions. Kinds include ordinary calls, tagged templates, macros, and constructor expressions. |

Swift version 2 adds an optional `swift` field to the syntax entries that need child spans for skeleton reconstruction.

- For a string literal argument or constant value, `shape` is `string`. The `interpolations` array carries each interpolation's delimiter span and its ordered raw arguments. A plain literal has an empty array.
- For a dictionary literal passed as `metadata:`, `shape` is `dictionary`. The `entries` array carries each raw key and value. String keys carry the same `string` shape.

The raw parent `text` and these child spans let Mesh recover literal text between interpolations, preserve the exact expressions, and handle nested syntax with the tree-sitter parse. Rescan cached Swift version 1 facts to recover these child spans. [Swift reconstruction gate](../../docs/gates/swift-skeleton.md)

`has_string_like_argument` is a syntax hint. It recognizes literals and templates directly or through forms such as concatenation, branches, object values, and dictionary values. Calls with identifier-only arguments and calls with zero arguments also appear. The resolver needs those calls for constants, receiver bindings, and wrappers. Sink recognition, scope resolution, and skeleton derivation run in later tasks.

## Limits and failure behavior

| Bound | Behavior |
| --- | --- |
| 524,288 input bytes | Larger input returns `SOURCE_TOO_LARGE` before the extractor borrows its payload. |
| 2,000 Unicode scalar values on a line | Lines split on LF and exclude an optional trailing CR. Longer lines return `LINE_TOO_LONG`. |
| 256 syntax tree levels | The extraction walk counts the root as level 1. A deeper walk returns `TREE_TOO_DEEP`. |
| 100,000 syntax tree nodes | The extraction walk counts named and anonymous nodes. A larger walk returns `TOO_MANY_NODES`. |
| 4,194,304 output bytes | The JSON writer rejects an output beyond this size with `OUTPUT_TOO_LARGE`. |
| 2 seconds from native entry | One monotonic deadline covers source validation, parsing, extraction, and JSON serialization. The parser checks through its progress callback. Extraction and the writer check the same deadline. Expiration returns `SCAN_TIMEOUT`. |

Invalid UTF-8 returns `INVALID_UTF8`. An unknown tag returns `UNSUPPORTED_LANGUAGE`. A null ABI argument returns `INVALID_INPUT`. Other internal failures use `GRAMMAR_UNAVAILABLE`, `PARSE_CANCELLED`, `INVALID_TREE_RANGE`, `ENCODE_FAILED`, or `NATIVE_PANIC`. An error returns no `FileFacts`.

The caller lends live Mesh ABI 1 buffers for the duration of the call. The archive returns Mesh-owned buffers and keeps no parser or source state between calls. It reads the supplied bytes without filesystem or network access, builds, or execution of source code.

Tree-sitter cancellation is cooperative. A native scanner can finish an operation after the deadline before the parser reaches a progress callback. The extraction limits apply after the parser builds its tree. A Rust unwind inside the extractor becomes `NATIVE_PANIC`. A native crash or an allocator abort can still end the process. Run every production call inside a fresh durable job attempt, as required by section 4. [Tree-sitter parser options](https://docs.rs/tree-sitter/0.26.13/tree_sitter/struct.Parser.html#method.parse_with_options)

## Build and verify

Use a C compiler for the target, Rust 1.99.0 at commit `b940084d7eb6a299eb4bfeb8e34901bc051e7ac4`, and the compiler and runtime archives from the Bind Mesh pin. The build follows mesh-codec's ABI 1 packaging and unwind strategy. `build-native.sh` builds with `Cargo.lock`, stages the static archive by target and SHA-256, and then replaces `mesh.toml` with the manifest for that target. [Bind Mesh toolchain](../../docs/mesh-pin.md) · [mesh-codec](../mesh-codec/README.md)

Set `MESHC` to the pinned compiler path if it is outside `PATH`. For an unpacked toolchain, set `MESH_RT_LIB_PATH` and `MESH_TEST_RT_LIB_PATH` to the absolute paths to the matching runtime archives. Run the package check from the Bind checkout.

```sh
native/mesh-treesitter/check.sh
```

The check runs the Rust tests, links and runs the Mesh tests, then links and runs the normal Mesh caller. It compares the caller's output byte for byte with `tests/fixtures/expected.jsonl`. The five synthetic files cover TypeScript, TSX, JavaScript, JSX, and Swift. The Mesh tests exercise errors through the native ABI, and the Rust tests cancel the real parser in each of the four grammars.
