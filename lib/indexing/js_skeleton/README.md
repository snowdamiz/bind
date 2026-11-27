# JavaScript and TypeScript skeleton reconstruction

The `js-skeleton` Mesh package reconstructs the nine JavaScript and TypeScript forms in §4. It reads source as data and performs no evaluation, file access, or module loading. [Code analysis plan](../../../docs/plan/04-code-analysis.md#typescript-and-javascript)

## Inputs

`JsSkeleton.decode_file(path, source, facts)` takes the original UTF-8 bytes and the raw JSON bytes from `Bindings.Treesitter.scan_file`. The package accepts FileFacts v1 for `js`, `jsx`, `ts`, and `tsx`. It uses calls and arguments, declaration spans and parameters, string constants, and module statements. Source bytes supply the syntax inside those spans, including helper bodies and template substitutions. [FileFacts v1](../../../native/mesh-treesitter/README.md#filefacts-version-1)

`JsSkeleton.reconstruct(file, call_index, style, files, links)` takes a zero-based index into `file.facts.calls`. The caller selects the call and its layout.

| Style | Layout |
| --- | --- |
| `Message` | First argument, including a tagged template argument. |
| `Console` | Arguments under the §4 `util.format` rules. |
| `Pino` | Optional leading merging object, then the message and format arguments. |
| `Winston` | Message and optional trailing meta object. |
| `WinstonSplat` | Winston layout with placeholder handling enabled. |

For constants across files, supply decoded FileFacts for the target files and a `module_link` for each resolved import or re-export. Links identify the importer path, module specifier, and target path. Resolution follows at most three links. It supports ES named, namespace, and default imports with static exports and re-exports.

## Output and limits

Each result has the literal and hole segments, numbered holes, and any static payload keys with their value expressions. Source references use half-open UTF-8 byte offsets and one-based lines and byte columns. Cooked literals keep source references to their raw spelling. An inlined expression keeps its helper source and the caller's argument references. Conditional branches share the original call reference in `variant_of`, up to four rows.

A result is `full` when all parts follow a reconstruction rule. It is `partial` when it has an opaque part or the payload has unproven keys. A message that reduces to a single opaque hole is `opaque`. The indexer can retain the call context and skip making a template for that row.

Binding resolution is conservative. Ambiguous declarations, mutable object uses, dynamic imports, and CommonJS bindings stay opaque. Helpers must be direct, stable local bindings with one supported return expression. When the source lexer cannot establish token boundaries, such as around a regular expression or division, the affected expression stays opaque and the file's bindings remain unresolved. The native schema supplies flat syntax spans. More coverage for these cases would need child ranges with grammar roles for the affected expressions and lexical binding identities for the unresolved references.

## Run the fixtures

Use Bind's pinned Mesh toolchain and Python 3.10 or later. Set `MESHC` to the compiler path if needed. For an unpacked toolchain, set `MESH_RT_LIB_PATH` to the matching runtime archive. [Build the pinned toolchain](../../../docs/mesh-pin.md#build-locally-on-apple-silicon)

```sh
./lib/indexing/js_skeleton/check.sh
```

The check links the native extractor to the Mesh fixture driver. It parses each source fixture and checks the resulting segments, hole hints, payload keys, variants, and source spans.
