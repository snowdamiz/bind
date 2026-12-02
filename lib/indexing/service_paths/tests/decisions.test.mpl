from PathGlobs import compile_glob, directory_glob, matches_glob, parent_directory, valid_repo_path, valid_literal_path
from ServicePaths import RepositoryManifests, ServiceMapping, SwiftTarget, compile_scope, detect_services, path_in_scope
from Workspace import PackageManifest

fn checked<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      checked(result)
  end
end

test("workspace detection sorts exact names and direct dependency paths across input permutations") do
  let root = PackageManifest { path: "package.json",
    source: """{"workspaces":["apps/*","packages/*","!packages/alpha"]}""" }
  let app = PackageManifest { path: "apps/shop/package.json",
    source: """{"name":"shop","dependencies":{"zeta":"*","shop":"*","alpha":"*","external":"1"}}""" }
  let alpha = PackageManifest { path: "packages/alpha/package.json",
    source: """{"name":"alpha","dependencies":{"shop":"*"}}""" }
  let zeta = PackageManifest { path: "packages/zeta/package.json", source: """{"name":"zeta"}""" }
  let input = RepositoryManifests {
    package_json: [zeta, app, alpha, root],
    pnpm_packages: ["packages/alpha", "packages/zeta", "!packages/zeta"],
    swift_targets: [],
    xcode_projects: []
  }
  let proposals = checked(detect_services(input, ["shop", "zeta", " shop ", "shop"]))
  assert_eq(List.map(proposals, fn p -> p.mapping.service_id end), ["alpha", "shop", "zeta"])
  assert_eq(List.map(proposals, fn p -> p.mapping.include_globs end),
    [["packages/alpha/**", "apps/shop/**"],
      ["apps/shop/**", "packages/alpha/**", "packages/zeta/**"],
      ["packages/zeta/**"]])
  assert_eq(List.map(proposals, fn p -> p.matches_observed_service end), [false, true, true])
  assert_eq(List.map(proposals, fn p -> p.mapping.exclude_globs end), [[], [], []])

  # Exclusions are source-local; the other workspace source can still
  # select the package. Neither dependency cycles nor JSON key order
  # add extra paths, and reordering all inputs preserves the proposals.
  let reordered_root = %{root | source:
    """{"workspaces":["!packages/alpha","packages/*","apps/*"]}"""}
  let reordered_app = %{app | source:
    """{"name":"shop","dependencies":{"external":"1","alpha":"*","shop":"*","zeta":"*"}}"""}
  let reordered_input = %{input |
    package_json: [reordered_root, alpha, reordered_app, zeta],
    pnpm_packages: List.reverse(input.pnpm_packages)}
  let reordered = checked(detect_services(reordered_input, ["zeta", "shop"]))
  assert_eq(List.map(reordered, fn p -> p.mapping.service_id end),
    List.map(proposals, fn p -> p.mapping.service_id end))
  assert_eq(List.map(reordered, fn p -> p.mapping.include_globs end),
    List.map(proposals, fn p -> p.mapping.include_globs end))
  assert_eq(List.map(reordered, fn p -> p.matches_observed_service end),
    List.map(proposals, fn p -> p.matches_observed_service end))

  let shop = List.get(proposals, 1)
  let shop_scope = checked(compile_scope(Some(shop.mapping)))
  assert(path_in_scope(shop_scope, "apps/shop/src/log.ts"))
  assert(path_in_scope(shop_scope, "packages/alpha/log.ts"))
  assert(path_in_scope(shop_scope, "packages/zeta/log.ts"))
  assert(!path_in_scope(shop_scope, "apps/shop-copy/src/log.ts"))
  let alpha_scope = checked(compile_scope(Some(List.head(proposals).mapping)))
  assert(path_in_scope(alpha_scope, "apps/shop/src/log.ts"))
  assert(!path_in_scope(alpha_scope, "packages/zeta/log.ts"))
end

test("path validation honors exact segment and code-point bounds") do
  let longest = String.repeat("é", 1024)
  let deepest = String.repeat("a/", 63) <> "file"
  assert(valid_repo_path(longest))
  assert(!valid_repo_path(longest <> "é"))
  assert(valid_repo_path(deepest))
  assert(!valid_repo_path("a/" <> deepest))
  assert(valid_repo_path("src/a.b/.hidden/.../log.ts"))
  for path in ["", ".", "..", "/root", "a/./b", "a/../b", "a//b", "a/", "Z:file", "a\\b", "a/\0b"] do
    assert(!valid_repo_path(path))
  end
  assert(valid_literal_path("src/(literal).ts"))
  for path in ["a/*", "a/?", "a/[b]", "a/{b}", "a/+(b)"] do
    assert(!valid_literal_path(path))
    assert(Result.is_err(directory_glob(path)))
  end
  assert_eq(parent_directory("package.json"), "")
  assert_eq(parent_directory("apps/shop/package.json"), "apps/shop")
  assert_eq(checked(directory_glob("")), "**")
  assert_eq(checked(directory_glob("apps/shop")), "apps/shop/**")
  assert(Result.is_err(directory_glob(String.repeat("a", 1024))))
end

test("directory mode and exact wildcard matches keep directory and file boundaries separate") do
  let file_tree = checked(compile_glob("apps/shop/**", false))
  let directory_tree = checked(compile_glob("apps/shop/**", true))
  assert(!matches_glob(file_tree, "apps/shop"))
  assert(matches_glob(directory_tree, "apps/shop"))
  assert(matches_glob(file_tree, "apps/shop/log.ts"))
  assert(!matches_glob(directory_tree, "apps/shop-copy/log.ts"))
  let wildcard_tree = checked(compile_glob("apps/*/**", true))
  assert(matches_glob(wildcard_tree, "apps/shop"))
  assert(matches_glob(wildcard_tree, "apps/shop/nested"))
  assert(!matches_glob(wildcard_tree, "other/apps/shop"))
  let nested = checked(compile_glob("apps/**/**/log?.ts", false))
  assert(matches_glob(nested, "apps/log1.ts"))
  assert(matches_glob(nested, "apps/shop/nested/logé.ts"))
  assert(!matches_glob(nested, "apps/shop/log12.ts"))
  let exact = checked(compile_glob("apps/shop/log.ts", false))
  assert(matches_glob(exact, "apps/shop/log.ts"))
  assert(!matches_glob(exact, "apps/shop/log.ts.bak"))
  let escaped = checked(compile_glob("src/(literal).+^$|?.ts", false))
  assert(matches_glob(escaped, "src/(literal).+^$|x.ts"))
  assert(!matches_glob(escaped, "src/literal.x.ts"))
  for glob in ["", "../**", "/**", "a/[b]", "a/{b}", "a/+(b)", "a//b"] do
    assert(Result.is_err(compile_glob(glob, true)))
    assert(Result.is_err(compile_glob(glob, false)))
  end
end

test("scope is include union minus exclude union and never accepts invalid paths") do
  let mapping = ServiceMapping {
    service_id: "shop",
    include_globs: ["**", "private/**"],
    exclude_globs: ["private/**", "private/**", "**/generated/**"]
  }
  let scope = checked(compile_scope(Some(mapping)))
  let whole_repository = checked(compile_scope(None))
  assert(path_in_scope(scope, "main.ts"))
  assert(!path_in_scope(scope, "private/log.ts"))
  assert(!path_in_scope(scope, "sub/generated/log.ts"))
  assert(path_in_scope(whole_repository, "private/log.ts"))
  assert(!path_in_scope(whole_repository, "sub/../log.ts"))
  assert(!path_in_scope(scope, "sub/../log.ts"))
  assert(Result.is_err(compile_scope(Some(%{mapping | service_id: " "}))))
  assert(Result.is_err(compile_scope(Some(%{mapping | service_id: "shop\0"}))))
  assert(Result.is_err(compile_scope(Some(%{mapping | include_globs: []}))))
end

test("Swift explicit package root and Xcode root retain exact names and reject duplicate families") do
  let swift = SwiftTarget { manifest_path: "client/Package.swift", name: "Kit", path: Some(".") }
  let input = RepositoryManifests {
    package_json: [],
    pnpm_packages: [],
    swift_targets: [swift],
    xcode_projects: ["Console.xcodeproj"]
  }
  let proposals = checked(detect_services(input, ["kit", "Console"]))
  assert_eq(List.map(proposals, fn p -> p.mapping.service_id end), ["Console", "Kit"])
  assert_eq(List.map(proposals, fn p -> p.mapping.include_globs end), [["**"], ["client/**"]])
  assert_eq(List.map(proposals, fn p -> p.matches_observed_service end), [true, false])
  assert(Result.is_err(detect_services(%{input | xcode_projects: ["Kit.xcodeproj"]}, [])))
end
