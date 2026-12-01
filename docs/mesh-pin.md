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

## The commit recorded today

`vendor/mesh` records `61f423a8a32eff8ab929df84c10411b17e5ff088`, upstream
`main` on 2026-11-26. On 2026-12-01 it was 98 commits behind upstream `main`,
which was then `4f58cd04`, the v0.1.13 release. The commits since include the
alignment fix for by-value sum types that `lib/parser` needs (M18), and the
checks of Mesh policy laws against their resolved types, scopes and packages
that D20 relies on. The first bump moves past both.
[Changes since the recorded commit](https://github.com/snowdamiz/mesh-lang/compare/61f423a8a32eff8ab929df84c10411b17e5ff088...main)

Upstream core verification and PostgreSQL 17.11 compatibility passed at the
recorded commit with Rust 1.100.0, including durable Jobs on Linux and macOS.
The Windows installer asset check and the Cloudflare registry deploy failed in
separate workflows.
[Core verification and PostgreSQL compatibility](https://github.com/snowdamiz/mesh-lang/actions/runs/45875238718) · [Release assets](https://github.com/snowdamiz/mesh-lang/actions/runs/45875238879/job/140116896265) · [Registry deploy](https://github.com/snowdamiz/mesh-lang/actions/runs/45875238805/job/140100973788)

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
`meshc --version` prints the package version, which is `meshc 0.1.8` at the
recorded commit. Check the source SHA with `git submodule status vendor/mesh`
from the Bind checkout.

To build the newest `main` before the bump job moves the submodule, replace
the first command with `git submodule update --init --remote vendor/mesh`.

At the recorded commit on Apple Silicon with LLVM 21.1.8, this build compiled
and ran the upstream durable Jobs fixture against disposable PostgreSQL 17.11.
The smoke check verified migration replay, transactional rollback, enqueue
replay, and one completed job with one recorded effect.
