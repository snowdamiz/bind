# T3.4.3 wrapper discovery checkpoint

Status is WIP. The pinned Mesh compiler at `61f423a8a32eff8ab929df84c10411b17e5ff088` type-checked `lib/indexing/wrapper_discovery`. The `construct view` smoke test passed against the pinned runtime. The staged native tree-sitter archive built with Rust 1.99.0 on Apple Silicon. Compiling `wrappers.test.mpl` reached Mesh code generation and panicked in `compiler/mesh-codegen/src/codegen/expr.rs:801` with `lowering names only bound variables and functions`. The outer CallSite and ambiguity assertions have yet to run.

## Resume the gate

Use Bind's pinned compiler and runtime. Set `MESHC`, `MESH_RT_LIB_PATH`, and `MESH_TEST_RT_LIB_PATH` to absolute paths when using a toolchain outside `.build/toolchain`.

```sh
lib/indexing/wrapper_discovery/check.sh
```

The script stages its own native crate, Mesh packages, and source fixtures in a temporary directory. To isolate the panic, use that staging layout and run each named test in `wrappers.test.mpl` separately. Narrow the failing test to the expression that triggers the panic. The empty-view test gives a passing baseline for the same package dependencies. Then rerun the full gate and verify the outer locations, composed frames, payload and level forwarding, overload candidate evidence, cycle rejection, and fifth-round boundary. [Bind Mesh pin](../mesh-pin.md) · [Wrapper plan](../plan/04-code-analysis.md#wrapper-discovery-is-a-fixpoint-over-an-approximate-call-graph)

## Integration contract

Use `NativeWrapperFacts.read_wrapper_facts` to read native call ownership, declaration ordinals, defaults, and labels. Build the commit's normalized facts, then call `WrapperDiscovery.seal_wrappers(commit, seeds, declarations, calls)` once. Reuse the view for `resolve_call(view, fact_ref)` on every file and use `sink_snapshot(view)` for canonical sink ordering. A `FactRef` is a repo-relative path and a zero-based ordinal in that file's declaration or call array, as specified by its enclosing type. The projected CallSite carries the outer location, owner, logger, chain, level, payload and skeleton. The caller supplies publication IDs, repo metadata, and hashing. [FileFacts schema](../../native/mesh-treesitter/README.md#filefacts-versions)

The caller owes an exhaustive candidate set at the highest matching tier, with explicit absence at each earlier tier. An incomplete lookup stops resolution at its tier. Resolving that evidence requires lexical scope and mutation checks, an import and re-export graph with CommonJS and workspace or alias rules, and Swift target membership, receiver-type and argument-label resolution. The caller also supplies the parameter-to-argument mapping and any Swift declared-sink signal after checking the default expression and message type. The fixture harness supplies bindings for its known sources to exercise the fixpoint independently of a production name resolver.

Forwarding evidence names eligible body calls and their message parameter. The caller proves exact lexical parameter reads before overlaying them on the existing skeleton output, including positional reads for level and payload. The freeze admits a wrapper only when its listed forwarding edges have compatible prior-round proofs. Calls used as witnesses return `ForwardingBody` to prevent duplicate projected rows. A complete set of known sinks with incompatible projections returns `ConflictingSinks`. Its candidate evidence survives without a chosen row. Other wrapper reads retain their original hole and source. Connecting the package to index jobs and persisting the view remain parent work.
