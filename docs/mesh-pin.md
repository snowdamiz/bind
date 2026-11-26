# Mesh development pin

Bind pins `snowdamiz/mesh-lang` at `61f423a8a32eff8ab929df84c10411b17e5ff088`
in `vendor/mesh`. This was upstream `main` on 2026-11-26, two commits ahead of
the plan's research revision, `9fc9031`. The newer revision includes durable
Jobs throughput changes and fixes for supervised recovery. Those changes landed
after the research review and passed upstream's database compatibility checks.
Bind uses the default fresh process for each attempt so native failures stay
isolated from the worker. [Upstream commit](https://github.com/snowdamiz/mesh-lang/commit/61f423a8a32eff8ab929df84c10411b17e5ff088) · [Changes since the research revision](https://github.com/snowdamiz/mesh-lang/compare/9fc9031...61f423a8a32eff8ab929df84c10411b17e5ff088)

Upstream core verification and PostgreSQL 17.11 compatibility passed at this
SHA with Rust 1.100.0, including durable Jobs on Linux and macOS. The Windows installer asset
check and the Cloudflare registry deploy failed in separate workflows.
[Core verification and PostgreSQL compatibility](https://github.com/snowdamiz/mesh-lang/actions/runs/45875238718) · [Release assets](https://github.com/snowdamiz/mesh-lang/actions/runs/45875238879/job/140116896265) · [Registry deploy](https://github.com/snowdamiz/mesh-lang/actions/runs/45875238805/job/140100973788)

This development pin is pending founder confirmation and Bind's P0 gates,
including the 100,000-job soak. Bind's Linux x86_64 toolchain build and cache
are tracked in T0.1.3. [Task breakdown](plan/21-task-breakdown.md) · [Mesh track](plan/18-roadmap.md#the-mesh-track)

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
`meshc --version` prints the package version, `meshc 0.1.8`. Check the source
SHA with `git submodule status vendor/mesh` from the Bind checkout.

On Apple Silicon with LLVM 21.1.8, this build compiled and ran the upstream
durable Jobs fixture against disposable PostgreSQL 17.11. The smoke check
verified migration replay, transactional rollback, enqueue replay, and one
completed job with one recorded effect.
