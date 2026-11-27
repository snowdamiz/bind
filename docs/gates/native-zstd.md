# Native zstd link gate

The published zstd gate at `099fd87bb86a5266bbd56fdc08da0957270b138a`
fails to link on macOS arm64 and Linux x86_64 with Rust 1.99.0
(`b940084d7eb6a299eb4bfeb8e34901bc051e7ac4`). The codec's custom panic
handler and the standard library in each Mesh runtime both define
`__rustc::rust_begin_unwind`. The test link fails with `libmesh_test_rt.a`
and the standalone zstd executable fails with `libmesh_rt.a`.

## Toolchain and checks

Both runs used Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` (meshc 0.1.8)
and LLVM 21.1.8. On Apple Silicon, Cargo built the Mesh compiler and both
runtime archives from the pinned source with Rust 1.99.0.

The Linux run used an Ubuntu 24.04 x86_64 container on Docker Desktop. The
toolchain tarball matched its published SHA-256, and all six entries in
`SHA256SUMS` passed. The container's Rust commit and host triple matched
`build-toolchain.txt`. [Bind toolchain build](https://github.com/snowdamiz/bind/actions/runs/45895017363/artifacts/15153743830)

To replay on Linux, set `MESHC`, `MESH_RT_LIB_PATH`, and
`MESH_TEST_RT_LIB_PATH` to the pinned compiler and runtime archives. Run
`native/mesh-codec/check-linux-x86_64.sh`. On macOS, use the individual
commands in the package README. [mesh-codec build and test](../../native/mesh-codec/README.md)

**Pass on both platforms.** Four Rust tests and six Mesh tests passed.
The standalone executable linked against the production runtime and printed
`zstd round-trip passed`.

On each target, SHA-256 matched for the `std` and `panic_unwind` archive
members across the codec, both Mesh runtimes, and `mesh-treesitter`. A
separate test and standalone executable linked both native packages and
round-tripped tree-sitter output through zstd on each platform.

The compiler guard rejected a different Rust toolchain and rejected a
compiler with the expected release but a different commit through both
`RUSTC` and `CARGO_BUILD_RUSTC`. Each rejected build left the archive
and manifest checksums intact. The pinned compiler reproduced both
checksums with failing wrappers configured.

## Downstream merge preview

The local merge into `4d2a5fbfc03cfec5d63a264233aba127b6d4fa98` reported
conflicts in `README.md`, `src/lib.rs`, and `tests/smoke/main.mpl` under
`native/mesh-codec`. Keep the downstream README and combined smoke.
Keep the downstream `src/lib.rs` and add the zstd Rust test module. Remove the
duplicate test-only Mesh copy symbols from `src/gzip/tests.rs` so both Rust
suites use the zstd test module's stubs.

The preview preserved the downstream gzip implementation, dependencies,
bindings, Mesh tests, and combined smoke byte for byte. On macOS, nine Rust
tests and 11 Mesh tests passed, and the standalone executable printed
`zstd and gzip round-trips passed`.
