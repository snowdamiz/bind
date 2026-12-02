# Service path detection

`ServicePaths.detect_services` returns service proposals for one repository. The
caller supplies repository-relative `package.json` paths and JSON text as
`Workspace.PackageManifest` values. The caller also supplies the decoded
`packages` list from `pnpm-workspace.yaml`, literal Swift target facts from
tree-sitter, and `.xcodeproj` directory paths. Detection uses these inputs in
memory.

Root `package.json` accepts a `workspaces` array or a `workspaces.packages`
array. Each source's `!` patterns remove directories from that source's
selection. A `.` pattern explicitly selects the repository root. Use `*` and
`?` inside a path segment and `**` as a segment to match across directories.
The same glob syntax applies to stored mappings. Other glob constructs return
an error.

Each named workspace package proposes its exact `name` as the service ID. Its
includes cover its own directory and the directories of selected workspace
packages whose exact names appear in `dependencies`. Each directory glob
covers its descendants, so service scopes can overlap. Swift target facts use
the literal target name and path from `.target` or `.executableTarget`. When
the path is omitted, detection proposes `Sources/<name>` relative to the
`Package.swift` directory. An Xcode project proposes its filename stem and
scopes files to its containing directory. Duplicate service IDs return an
error. `matches_observed_service` uses a case-sensitive comparison with the
supplied service IDs. Other proposals need developer confirmation.
[Service mapping plan](../../../docs/plan/04-code-analysis.md#monorepos-map-each-service-to-path-globs)
· [Call-site index gate](../../../docs/gates/callsite-index.md#service-and-release-authority)

`compile_scope(Some(mapping))` prepares the stored include and exclude globs.
`path_in_scope` requires an exact repository-relative path that matches an
include and passes the excludes. `compile_scope(None)` covers the whole
repository. All scopes reject paths with absolute prefixes, backslashes,
empty segments, or `.` or `..` segments.

The detector accepts up to 512 total package manifests, Swift target facts,
and Xcode projects, plus up to 512 observed IDs. Each workspace source accepts
64 patterns. A package manifest can contain up to 131,072 Unicode code points,
and the package manifests together can contain up to 2,097,152. A package can
list up to 512 dependencies. Stored scopes accept up to 512 total globs.
Repository paths and globs accept up to 1,024 code points and 64 segments.

Run the native fixture from the repository root with the pinned Mesh compiler.

```sh
meshc test lib/indexing/service_paths
```

The package is a pure detector and scope predicate; its caller owns reading
the literal manifests, applying an exact-name proposal, and persisting
developer-approved mappings. It does not perform repository access, parse
YAML or Swift source on its own, execute project code, or modify an index.
With no mapping, callers use the whole-repository fallback without awarding
the service-path alignment tie-break.

The recovered fixture tests both npm and pnpm workspaces, shared dependency
paths, exact observed IDs and Swift/Xcode facts. The additional decisions
fixture tests order independence, source-local excludes, cyclic direct
dependencies and path and glob boundaries. The configured active law root has no executable laws yet. The exact
Mesh pin reports three target-specific unsupported obligations in
[`laws-pending/`](laws-pending/README.md). The repository law and pending
law gates classify those obligations without changing the compiler or
the implementation. See the gate receipt for the exact commands and
results.

[Decision laws and proofs](laws/README.md) ·
[Recovery and qualification gate](../../../docs/gates/service-paths.md)
