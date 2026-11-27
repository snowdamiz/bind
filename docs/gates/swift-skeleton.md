# T3.3.3 Swift skeleton reconstruction

Build and run the gate from the Bind checkout with Rust 1.99.0 and the Bind Mesh toolchain. For a compiler installed elsewhere, set `MESHC` to its absolute path and set the Mesh runtime archive paths for that toolchain. [Bind Mesh pin](../mesh-pin.md)

```sh
make toolchain
lib/indexing/swift_skeleton/check.sh
```

The gate calls the linked `mesh-treesitter` archive with one Swift source fixture for each §4 construct. It checks the reconstructed segments, hole order, printf hints, privacy, dictionary keys, wrapper substitution, and constants. Additional checks cover dynamic and recovered messages, UTF-8 byte offsets and columns, and Swift FileFacts v1. Swift source enters the gate as bytes and is parsed as data. On Apple Silicon the gate passed ten Mesh tests. [§4 code analysis](../plan/04-code-analysis.md#each-construct-has-one-reconstruction-rule)

`decode_file_facts` accepts the FileFacts bytes and a file identifier. The caller supplies the call index, message argument index, and sink style to `reconstruct`. For a constant reference, the caller supplies the literal using the declaration index from name resolution. For a wrapper, the caller supplies the span of the forwarded parameter use to `wrapper_frame` and applies the result with `apply_frame`. Each hole and metadata value keeps the file and exact byte range of its source expression.

Swift FileFacts v1 flattens a message to the text and span of its outer syntax node. In the opaque fixture, the Swift grammar distinguishes the comma and parenthesis inside `/[),]/` from the delimiters of the surrounding interpolation. A split on source punctuation would also mistake the inner dictionary in the metadata fixture for entries in the outer dictionary. Swift v2 carries the interpolation delimiters and labeled expression spans, plus the key and value syntax of a `metadata:` dictionary. The existing `scan_file` arguments and ABI apply to both versions. [Native FileFacts schema](../../native/mesh-treesitter/README.md#filefacts-versions)

The package keeps unknown renders opaque and keeps stable surrounding text as a partial skeleton. FileFacts v1 and files with parser recovery take the conservative path where the required syntax is missing or uncertain. Unsupported format conversions, including dynamic width and precision, yield an opaque message. The format rules cover fixed width and precision, length modifiers, and positional arguments for the conversions named by §4. [Apple String Format Specifiers](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/Strings/Articles/formatSpecifiers.html)
