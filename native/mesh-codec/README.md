# mesh-codec

`Bindings.Codec` exports two Mesh ABI 1 functions backed by a Rust static
archive and a vendored copy of zstd.

| Function | Contract |
| --- | --- |
| `zstd_encode(input :: Bytes) -> Bytes!String` | Writes one zstd frame at level 3. Input can be empty or up to 16 MiB. |
| `zstd_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String` | Decodes a zstd stream, including concatenated frames. The inclusive output limit is 0 through 16 MiB. Each frame must fit a 16 MiB decoder window. |

`ZSTD_OUTPUT_TOO_LARGE` means the decoded stream exceeds the caller's limit.
`ZSTD_INVALID_LIMIT` means the caller supplied a limit outside the supported
range. Empty wire input, malformed or truncated streams, and unsupported
frames return `ZSTD_DECODE_FAILED`. An oversized encode input returns
`ZSTD_INPUT_TOO_LARGE`. An encoder failure returns `ZSTD_ENCODE_FAILED`.

## Build and test

Use Rust 1.99.0 (commit `b940084d7`) and a C compiler for the target. The codec
and both Mesh runtime archives use Rust's standard library and default unwind
strategy. Build the archives with the same Rust compiler. For an unpacked
[Bind Mesh toolchain](../../docs/mesh-pin.md), verify `mesh-pin.txt`,
`build-toolchain.txt`, and `SHA256SUMS`, then set `MESH_RT_LIB_PATH` and
`MESH_TEST_RT_LIB_PATH` to the absolute paths to the two runtime archives.

`build-native.sh` checks the compiler selected by rustup and the active compiler
override from `RUSTC` or `CARGO_BUILD_RUSTC`. It builds the archive with the
checked rustup compiler and disables compiler wrappers for that build. Leave
`RUSTUP_TOOLCHAIN` unset to use the package pin, or set it to `1.99.0`.

Run these commands from the Bind checkout with the pinned `meshc` on `PATH`.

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

The Linux x86_64 check builds the archive, runs the Rust and Mesh tests, and runs
the zstd smoke executable linked against the standard Mesh runtime. Set `MESHC`
to the compiler path when it is outside `PATH`.

```sh
native/mesh-codec/check-linux-x86_64.sh
```
