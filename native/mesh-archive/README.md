# mesh-archive

`Bindings.Archive` extracts a streamed repository tarball into a private
checkout directory. The bindings use the same Mesh ABI 1 types and Rust
toolchain as [mesh-codec](../mesh-codec).

| Binding | Contract |
| --- | --- |
| `open(parent :: Bytes) -> Int` | Takes the UTF-8 path to an existing, caller-controlled scratch parent. Returns a positive handle, including when initialization encountered an error. Returns 0 if the registry has no free slot. |
| `push(handle :: Int, chunk :: Bytes) -> Bool` | Feeds up to 64 KiB synchronously. Use the return value to continue or stop the stream. When an operation fails, the handle records its first error and releases the partial checkout. |
| `close(handle :: Int, completed :: Bool) -> String!String` | Consumes the handle and returns its first error or the absolute checkout path. Pass `true` after the transport has completed successfully. Pass `false` after any interrupted transport or stopped callback. |

Call `close` once for every positive handle, even when the first `push`
fails. A second close returns `ARCHIVE_INVALID_HANDLE`. Closing 0 returns
`ARCHIVE_HANDLE_LIMIT`. A caller owns a successful checkout and its eventual
cleanup. Archive paths remain relative to the returned directory, including
any GitHub-generated top-level directory.

The scratch parent must be trusted and protected against directory replacement.
Each extraction creates a unique directory with mode 0700. It creates parent
directories with mode 0700 and regular files exclusively with mode 0600.
Duplicate paths and conflicting file or directory names fail the extraction.
Archive permissions, timestamps and ownership are ignored. An aborted or
failed extraction releases its temporary directory. A process killed before
close can leave an attempt directory for the caller's scratch cleanup.

## Limits

- Keeps `.ts`, `.tsx`, `.mts`, `.cts`, `.js`, `.jsx`, `.mjs`, `.cjs` and
  `.swift`, plus `package.json`, `tsconfig.json`, `pnpm-workspace.yaml`, `Package.swift`,
  `bind.yaml` and README files. The README basename is case-insensitive.
- Skips directory components named `node_modules`, `dist`, `build`, `.build`,
  `Pods`, `Carthage`, `DerivedData` or `vendor`, regardless of case.
- Skips non-regular files, files larger than 1 MiB, absolute paths, traversal
  components and Windows-style paths. Retained paths can have at most 64
  components, 255 bytes per component and 4,096 bytes overall, subject to the
  filesystem's own limits.
- Stops at 50,000 retained files, 2 GiB of retained contents, or 100,000
  created directories if the next write would exceed the limit. Skipped
  entries do not count toward the retained-file limits.
- Caps gzip input and expanded tar at 4 GiB each. The expanded byte count
  stays within 200 times the consumed gzip bytes plus 16 MiB. Tar metadata
  records are capped at 16 KiB each and the handle registry holds up to 32
  open attempts per process.
- Accepts one gzip member with a valid trailer and tar with two zero end
  blocks and optional zero padding. Supports USTAR paths, Git's global
  PAX comment and local PAX long paths, and GNU long names. Sparse entries
  are skipped. Truncation, malformed headers and trailing data fail close.

Only a decoder window, a 32 KiB output buffer, one tar header, bounded
metadata, a path and one open output file are needed per active extraction.
Discarded entry bodies are streamed past without allocating for their size.

## Build and check

Use Rust 1.99.0 and Mesh runtime archives built with that same compiler.
[Bind Mesh toolchain](../../docs/mesh-pin.md).

```sh
cd native/mesh-archive
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
./build-native.sh
./check-mesh.sh
cargo test --locked --release extract::tests::large_checkout -- --ignored --exact --nocapture
```

The last check generates a gzip stream of at least 500 MB on disk, feeds 8 KiB
chunks, and compares all 500 restored files with their generated contents.
Allow about 1 GB of free temporary disk space. On Linux the test prints its
peak resident set size. Run it in a memory-capped Linux container to enforce
a process and page-cache budget.

`build-native.sh` writes a SHA-256-addressed static archive and its ABI 1
manifest for the selected target. `check-mesh.sh` uses a disposable parent
and calls all three bindings in a Mesh test. Set `MESHC`, `MESH_RT_LIB_PATH` and
`MESH_TEST_RT_LIB_PATH` to the compiler and runtime paths when they are outside
the default toolchain location.

There is one Honggfuzz target per binding. On Linux, install `cargo-hfuzz`
with `cargo install --locked honggfuzz --version 0.5.63`. Run each target
from `fuzz/`.

```sh
export HFUZZ_BUILD_ARGS="--locked"
export HFUZZ_RUN_ARGS="-N 5000 -n 1 --exit_upon_crash"
for target in open push close; do
  cargo hfuzz run "$target"
done
```

The push harness accepts gzip seeds prefixed by an even control byte and raw
tar seeds prefixed by an odd control byte.
