from PathGlobs import PathGlob, compile_glob, matches_glob, parent_directory, valid_literal_path

pub struct PackageManifest do
  path :: String
  source :: String
end

pub struct WorkspacePackage do
  name :: String
  directory :: String
  dependencies :: List<String>
end

struct PackageDependencies do
  dependencies :: Map<String, String>
end deriving(Json)

struct WorkspaceRules do
  include :: List<PathGlob>
  exclude :: List<PathGlob>
end

fn workspace_patterns(value :: Json) -> List<String>!String do
  let array = case Json.object_get(value, "packages") do
    Ok(packages) -> packages
    Err(_) -> value
  end
  let size = Json.array_length(array)?
  if size > 64 do
    return Err("Workspace has more than 64 patterns")
  end
  let patterns = for index in 0..size do
    Json.as_string(Json.array_get(array, index)?)?
  end
  Ok(patterns)
end

fn npm_patterns(manifests :: List<PackageManifest>) -> List<String>!String do
  case List.find(manifests, fn manifest -> manifest.path == "package.json" end) do
    None -> Ok([])
    Some(manifest) ->
      let root = Json.parse(manifest.source)?
      if !String.starts_with(String.trim_start(manifest.source), "{") do
        return Err("Root package.json must be an object")
      end
      case Json.object_get(root, "workspaces") do
        Ok(value) -> workspace_patterns(value)
        Err(_) -> Ok([])
      end
  end
end

fn compile_workspace_pattern(pattern :: String) -> PathGlob!String do
  if String.length(pattern) > 1024 do
    return Err("Workspace pattern is too long")
  end
  let relative = if String.starts_with(pattern, "./") do
    String.slice(pattern, 2, String.length(pattern))
  else
    pattern
  end
  let directory = if String.ends_with(relative, "/") && relative != "/" do
    String.slice(relative, 0, String.length(relative) - 1)
  else
    relative
  end
  if directory == "." || pattern == "./" do
    Ok(PathGlob.ExactPath("."))
  else
    compile_glob(directory, true)
  end
end

fn negative(pattern :: String) -> Bool do
  String.starts_with(pattern, "!")
end

fn workspace_rules(patterns :: List<String>) -> WorkspaceRules!String do
  if List.length(patterns) > 64 do
    return Err("Workspace has more than 64 patterns")
  end
  let include = for pattern in List.filter(patterns, fn pattern -> !negative(pattern) end) do
    compile_workspace_pattern(pattern)?
  end
  let exclude = for pattern in List.filter(patterns, negative) do
    compile_workspace_pattern(String.slice(pattern, 1, String.length(pattern)))?
  end
  Ok(WorkspaceRules { include: include, exclude: exclude })
end

fn selects(rules :: WorkspaceRules, directory :: String) -> Bool do
  let included = if directory == "" do
    List.any(rules.include,
      fn glob -> case glob do
        PathGlob.ExactPath(".") -> true
        _ -> false
      end end)
  else
    List.any(rules.include, fn glob -> matches_glob(glob, directory) end)
  end
  let path = if directory == "" do
    "."
  else
    directory
  end
  included && !List.any(rules.exclude, fn glob -> matches_glob(glob, path) end)
end

fn validate_manifests(manifests :: List<PackageManifest>) -> Int!String do
  let paths = for manifest in manifests do
    if !valid_literal_path(manifest.path)
      || List.last(String.split(manifest.path, "/")) != "package.json" do
      return Err("Invalid package.json path")
    end
    manifest.path
  end
  if Set.size(Set.from_list(paths)) != List.length(paths) do
    return Err("Duplicate package.json path")
  end
  List.reduce(manifests,
    Ok(0),
    fn total, manifest do
      let count = total?
      let length = String.length(manifest.source)
      if length > 131_072 || count + length > 2_097_152 do
        Err("Package manifests exceed the input size limit")
      else
        Ok(count + length)
      end
    end)
end

fn read_package(manifest :: PackageManifest) -> Option<WorkspacePackage>!String do
  if !String.starts_with(String.trim_start(manifest.source), "{") do
    return Err("Workspace package.json must be an object")
  end
  let fields = Json.parse(manifest.source)?
  case Json.object_get(fields, "name") do
    Err(_) -> Ok(None)
    Ok(value) ->
      let name = Json.as_string(value)?
      let dependencies = case Json.object_get(fields, "dependencies") do
        Err(_) -> []
        Ok(entries) ->
          let fields = PackageDependencies.from_json(Json.encode(json { dependencies: entries }))?
          Map.keys(fields.dependencies)
      end
      if List.length(dependencies) > 512 do
        return Err("Workspace package has more than 512 dependencies")
      end
      Ok(Some(WorkspacePackage {
        name: name,
        directory: parent_directory(manifest.path),
        dependencies: dependencies
      }))
  end
end

pub fn workspace_packages(manifests :: List<PackageManifest>,
  pnpm_packages :: List<String>) -> List<WorkspacePackage>!String do
  let _ = validate_manifests(manifests)?
  let npm = workspace_rules(npm_patterns(manifests)?)?
  let pnpm = workspace_rules(pnpm_packages)?
  let selected = List.filter(manifests,
    fn manifest do
      let directory = parent_directory(manifest.path)
      selects(npm, directory) || selects(pnpm, directory)
    end)
  let packages = for manifest in selected do
    read_package(manifest)?
  end
  Ok(List.flat_map(packages,
    fn package -> case package do
      Some(value) -> [value]
      None -> []
    end end))
end
