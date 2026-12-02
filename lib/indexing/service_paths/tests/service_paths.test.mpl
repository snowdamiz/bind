from ServicePaths import (
  RepositoryManifests,
  ServiceMapping,
  ServiceProposal,
  SwiftTarget,
  compile_scope,
  detect_services,
  path_in_scope
)
from Workspace import PackageManifest

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn manifest(path :: String, json_text :: String) -> PackageManifest do
  PackageManifest { path: path, source: json_text }
end

fn repository(packages :: List<PackageManifest>, pnpm :: List<String>) -> RepositoryManifests do
  RepositoryManifests {
    package_json: packages,
    pnpm_packages: pnpm,
    swift_targets: [],
    xcode_projects: []
  }
end

fn proposal(proposals :: List<ServiceProposal>, id :: String) -> ServiceProposal do
  case List.find(proposals, fn entry -> entry.mapping.service_id == id end) do
    Some(entry) -> entry
    None -> panic("Missing proposal for #{id}")
  end
end

test("workspace monorepo maps each package to exact service IDs and direct dependency globs") do
  let packages = [
    manifest("packages/core/package.json", """{"name":"core"}"""),
    manifest("package.json",
      """
      {"name":"repo","workspaces":{"packages":["./apps/*/","packages/*"]}}
      """),
    manifest("apps/checkout/package.json",
      """
      {"name":"@shop/Checkout","dependencies":{"@shop/logger":"workspace:*","external":"1"},
        "devDependencies":{"core":"workspace:*"}}
      """),
    manifest("packages/logger/package.json",
      """
      {"name":"@shop/logger","dependencies":{"core":"workspace:*","@shop/logger":"workspace:*"}}
      """),
    manifest("tools/nested/reporting/package.json",
      """
      {"name":"reporting","dependencies":{"@shop/checkout":"workspace:*"}}
      """),
    manifest("tools/reporting/package.json", """{"name":"Reporting"}"""),
    manifest("tools/fixtures/mock/package.json", """{"name":"mock"}"""),
    manifest("other/unselected/package.json", "unparsed file")
  ]
  let input = repository(packages,
    ["tools/**/reporting", "tools/fixtures/**", "!tools/fixtures/**"])
  let observed = ["@shop/Checkout", "@shop/LOGGER", "reporting", " core "]
  let proposals = require(detect_services(input, observed))
  assert_eq(List.map(proposals, fn candidate -> candidate.mapping.service_id end),
    ["@shop/Checkout", "@shop/logger", "Reporting", "core", "reporting"])
  let checkout = proposal(proposals, "@shop/Checkout")
  assert(checkout.matches_observed_service)
  assert_eq(checkout.mapping.include_globs, ["apps/checkout/**", "packages/logger/**"])
  assert_eq(checkout.mapping.exclude_globs, [])
  let logger = proposal(proposals, "@shop/logger")
  assert(!logger.matches_observed_service)
  assert_eq(logger.mapping.include_globs, ["packages/logger/**", "packages/core/**"])
  let core = proposal(proposals, "core")
  assert(!core.matches_observed_service)
  assert_eq(core.mapping.include_globs, ["packages/core/**"])
  let report = proposal(proposals, "reporting")
  assert(report.matches_observed_service)
  assert_eq(report.mapping.include_globs, ["tools/nested/reporting/**"])
  assert(!proposal(proposals, "Reporting").matches_observed_service)
  assert_eq(proposal(proposals, "Reporting").mapping.include_globs, ["tools/reporting/**"])
  let scope = require(compile_scope(Some(checkout.mapping)))
  assert(path_in_scope(scope, "apps/checkout/src/nested/route.ts"))
  assert(path_in_scope(scope, "packages/logger/lib/log.js"))
  assert(!path_in_scope(scope, "packages/logger"))
  assert(!path_in_scope(scope, "packages/core/lib/log.js"))
  assert(!path_in_scope(scope, "apps/checkout-copy/route.ts"))
  assert(!path_in_scope(scope, "Apps/checkout/route.ts"))
  let reversed = %{input | package_json: List.reverse(packages)}
  assert_eq(List.map(require(detect_services(reversed, observed)),
      fn entry -> entry.mapping.include_globs end),
    List.map(proposals, fn entry -> entry.mapping.include_globs end))
end

test("array workspaces support an explicit root and select nested non-excluded packages") do
  let input = repository([
      manifest("package.json", """{"name":"root","workspaces":[".","pkg/**", "!pkg/old/**"]}"""),
      manifest("pkg/package.json", """{"name":"parent"}"""),
      manifest("pkg/nested/kid/package.json", """{"name":"kid","dependencies":{"parent":"*"}}"""),
      manifest("pkg/old/package.json", """{"name":"old"}"""),
      manifest("pkg/old/deep/package.json", """{"name":"old-deep"}""")
    ],
    [])
  let proposals = require(detect_services(input, []))
  assert_eq(List.map(proposals, fn entry -> entry.mapping.service_id end),
    ["kid", "parent", "root"])
  assert_eq(proposal(proposals, "kid").mapping.include_globs, ["pkg/nested/kid/**", "pkg/**"])
  assert_eq(proposal(proposals, "root").mapping.include_globs, ["**"])
end

test("mapped scope applies anchored includes and excludes and absent mapping covers valid paths") do
  let mapping = ServiceMapping {
    service_id: "app",
    include_globs: ["apps/*/**/foo?.ts", "shared/exact.ts"],
    exclude_globs: ["**/__generated__/**", "apps/*/private/**"]
  }
  let scope = require(compile_scope(Some(mapping)))
  let whole_repo = require(compile_scope(None))
  for path in ["apps/shop/foo1.ts", "apps/shop/nested/fooé.ts", "shared/exact.ts"] do
    assert(path_in_scope(scope, path))
  end
  for path in [
    "apps/shop/__generated__/foo1.ts",
    "apps/shop/private/foo1.ts",
    "apps/shop/foo12.ts",
    "apps/shop/foo1xts",
    "sub/apps/shop/foo1.ts",
    "other/shared/exact.ts",
    "apps/shop/foo1.ts.bak"
  ] do
    assert(!path_in_scope(scope, path))
    assert(path_in_scope(whole_repo, path))
  end
  for path in [
    "",
    ".",
    "/src/log.ts",
    "src/../log.ts",
    "src//log.ts",
    "src\\log.ts",
    "C:src/log.ts",
    "src/",
    "src/\0log.ts"
  ] do
    assert(!path_in_scope(scope, path))
    assert(!path_in_scope(whole_repo, path))
  end
  assert(Result.is_err(compile_scope(Some(%{mapping | include_globs: []}))))
  assert(Result.is_err(compile_scope(Some(%{mapping | exclude_globs: ["../**"]}))))
end

test("Swift target facts and Xcode projects resolve relative to their containing package") do
  let input = repository([], [])
  let swift = [
    SwiftTarget { manifest_path: "client/toolkit/Package.swift", name: "Kit", path: None },
    SwiftTarget {
      manifest_path: "client/toolkit/Package.swift",
      name: "Command",
      path: Some("Internal/Command")
    }
  ]
  let manifests = %{input | swift_targets: swift, xcode_projects: ["client/ios/Client.xcodeproj"]}
  let proposals = require(detect_services(manifests, ["Command", "client"]))
  assert_eq(proposal(proposals, "Kit").mapping.include_globs, ["client/toolkit/Sources/Kit/**"])
  assert_eq(proposal(proposals, "Command").mapping.include_globs,
    ["client/toolkit/Internal/Command/**"])
  assert(proposal(proposals, "Command").matches_observed_service)
  assert_eq(proposal(proposals, "Client").mapping.include_globs, ["client/ios/**"])
  assert(!proposal(proposals, "Client").matches_observed_service)
  let invalid = %{List.head(swift) | path: Some("../elsewhere")}
  assert(Result.is_err(detect_services(%{input | swift_targets: [invalid]}, [])))
end

test("invalid and over-limit workspace inputs fail before proposals are returned") do
  let root = manifest("package.json", """{"workspaces":["apps/*"]}""")
  let app = manifest("apps/a/package.json", """{"name":"app"}""")
  let duplicate = manifest("apps/b/package.json", """{"name":"app"}""")
  let no_manifests = repository([], [])
  assert(Result.is_err(detect_services(repository([root, app, duplicate], []), [])))
  assert(Result.is_err(detect_services(repository([root, app, app], []), [])))
  assert(Result.is_err(detect_services(repository([root, manifest("../package.json", "{}")], []),
    [])))
  assert(Result.is_err(detect_services(repository([root, manifest("apps/a/package.json", "{")], []),
    [])))
  assert(Result.is_err(detect_services(repository([
        manifest("package.json", """{"workspaces":[2]}""")
      ],
      []),
    [])))
  assert(Result.is_err(detect_services(repository([], ["apps/**", "!../**"]), [])))
  assert(Result.is_err(detect_services(repository([], ["/apps/**"]), [])))
  let large = manifest("package.json", String.repeat(" ", 131_073))
  assert(Result.is_err(detect_services(repository([large], []), [])))
  let too_many = List.map(Range.to_list(0..65), fn index -> "apps/app-#{index}" end)
  assert(Result.is_err(detect_services(repository([], too_many), [])))
  assert(Result.is_err(detect_services(no_manifests, [" "])))
  assert_eq(List.length(require(detect_services(repository([app], []), ["app"]))), 0)
end
