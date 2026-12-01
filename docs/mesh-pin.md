# Mesh version

Bind builds against the newest upstream `main` of `snowdamiz/mesh-lang` (D19 in
the [decisions log](plan.md#decisions)). The language keeps getting improvements
and fixes, and Bind dogfoods it, so Bind takes each change as soon as it lands.
Bind never stays on an old commit to avoid a change. When the newest `main`
breaks Bind, the fix goes into Mesh or into Bind, whichever is wrong.
[Mesh track rules](plan/18-roadmap.md#the-mesh-track)

`vendor/mesh` is a submodule, so each Bind commit still records the exact Mesh
commit it built with. The hourly bump job (T0.1.8) moves it to the newest
`main`. [Task breakdown](plan/21-task-breakdown.md)

## How to check the recorded commit

From the Bind checkout, run:

```sh
git ls-tree HEAD -- vendor/mesh
git ls-remote https://github.com/snowdamiz/mesh-lang.git refs/heads/main
```

The first command reports the exact gitlink for that Bind revision. The second
reports current upstream `main`; it may have changed since that revision was
built. The Mesh toolchain workflow validates the checkout, records its source
SHA beside the binary and runs the Bind Mesh unit suites. A bump is not
qualified just because the checkout or version command succeeds.

The initial source revision was
`61f423a8a32eff8ab929df84c10411b17e5ff088` (2026-11-26). The first D19
candidate moves past the upstream by-value sum alignment fix for M18, and the
law-inventory improvements D20 needs. The parser's GC stress and optimized
build qualification are still separate checks; see
[the parser README](../lib/parser/README.md#compiler-qualification).

## Build locally on Apple Silicon

Use Xcode's command-line tools, Rust 1.99.0 from `rustup`, and Homebrew
`llvm@21`. Run these commands from the Bind checkout. If you installed
`rustup` with Homebrew, first add `$(brew --prefix rustup)/bin` to your `PATH`.

```sh
git submodule update --init --depth 1 vendor/mesh
git submodule status vendor/mesh
cd vendor/mesh
export LLVM_SYS_211_PREFIX="$(brew --prefix llvm@21)"
cargo +1.99.0 build --locked -p meshc -p mesh-rt -p mesh-test-rt
./target/debug/meshc --version
```

The debug build puts `meshc`, `libmesh_rt.a`, and `libmesh_test_rt.a` in
`vendor/mesh/target/debug`.
Current Mesh `meshc --version` includes its source Git SHA. CI compares that
SHA with the gitlink. Check the exact source from the Bind checkout with
`git submodule status vendor/mesh`.

To build the newest `main` before the bump job moves the submodule, replace
the first command with `git submodule update --init --remote vendor/mesh`.

At the initial November 26 commit on Apple Silicon with LLVM 21.1.8, this build compiled
and ran the upstream durable Jobs fixture against disposable PostgreSQL 17.11.
The smoke check verified migration replay, transactional rollback, enqueue
replay, and one completed job with one recorded effect.
