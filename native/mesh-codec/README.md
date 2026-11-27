# mesh-codec

`Bindings.Codec` exports Mesh ABI 1 functions backed by a Rust static archive.
It uses vendored zstd and libz-rs with its C allocator for gzip.

| Function | Contract |
| --- | --- |
| `zstd_encode(input :: Bytes) -> Bytes!String` | Writes one zstd frame at level 3. Input can be empty or up to 16 MiB. |
| `zstd_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String` | Decodes a zstd stream, including concatenated frames. The inclusive output limit is 0 through 16 MiB. Each frame must fit a 16 MiB decoder window. |
| `gzip_encode(input :: Bytes) -> Bytes!String` | Writes one gzip member at level 3. Input can be empty or up to 16 MiB. |
| `gzip_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String` | Decodes one or more concatenated gzip members. The inclusive output limit is 0 through 16 MiB across the entire stream. |

`ZSTD_OUTPUT_TOO_LARGE` means the decoded stream exceeds the caller's limit.
`ZSTD_INVALID_LIMIT` means the caller supplied a limit outside the supported
range. Empty wire input, malformed or truncated streams, and unsupported
frames return `ZSTD_DECODE_FAILED`. An oversized encode input returns
`ZSTD_INPUT_TOO_LARGE`. An encoder failure returns `ZSTD_ENCODE_FAILED`.

`gzip_decode` returns `GZIP_OUTPUT_TOO_LARGE` if the stream exceeds the limit
and `GZIP_INVALID_LIMIT` if the limit is outside the supported range. It
returns `GZIP_DECODE_FAILED` for empty wire input, malformed or truncated
members, checksum failures, and trailing garbage. A valid empty gzip member
decodes with a zero limit. `gzip_encode` returns `GZIP_INPUT_TOO_LARGE` for an
oversized input and `GZIP_ENCODE_FAILED` for an encoder failure.

## Build and test

Install Rust 1.99.0 through rustup and use a C compiler for the target. The
codec and both Mesh runtime archives share Rust's standard library and default
unwind panic strategy. Build all three archives with the same rustc from the
[Bind Mesh toolchain](../../docs/mesh-pin.md). For a packaged toolchain, check
`mesh-pin.txt`, `build-toolchain.txt`, and `SHA256SUMS` before using its
`meshc` and runtime archives.

`build-native.sh` checks the active rustup compiler and any compiler override
from `RUSTC` or `CARGO_BUILD_RUSTC` before building or publishing an archive.
It invokes Cargo with the checked rustup compiler and disables compiler
wrappers for the archive build. Set `RUSTUP_TOOLCHAIN` to `1.99.0` or leave it
unset to use the package pin.

Run these commands from the Bind checkout with the pinned `meshc` on `PATH`.
For an unpacked toolchain, set `MESH_RT_LIB_PATH` and `MESH_TEST_RT_LIB_PATH`
to the absolute paths to its `libmesh_rt.a` and `libmesh_test_rt.a`.

```sh
rustup toolchain install 1.99.0 --profile minimal
(cd native/mesh-codec && cargo test --locked)
native/mesh-codec/build-native.sh
meshc test native/mesh-codec/tests/codec.test.mpl
mkdir -p .build
meshc build native/mesh-codec/tests/smoke --output .build/codec-smoke
.build/codec-smoke
```

Use an explicit Rust target triple as the argument to `build-native.sh` when
cross-compiling with a toolchain for that target. Each run writes one target
entry to `mesh.toml`. The entry uses a package-relative path and a SHA-256
computed from the built archive. Identical archive bytes for the same target
produce identical manifests.

Add `mesh-codec` as a path dependency in the consuming project's `mesh.toml`
and import `Bindings.Codec`. The test project uses this same dependency setup.

## Run the Linux x86_64 check

The Linux x86_64 check builds the archive, runs the Rust and Mesh tests, and
builds and runs the smoke program against the normal Mesh runtime. Set
`MESHC` to the compiler path when it is outside `PATH`.

```sh
native/mesh-codec/check-linux-x86_64.sh
```
