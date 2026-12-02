from PathGlobs import (
  PathGlob,
  compile_glob,
  directory_glob,
  matches_glob,
  parent_directory,
  valid_literal_path,
  valid_repo_path
)
from Workspace import PackageManifest, WorkspacePackage, workspace_packages

pub struct SwiftTarget do
  manifest_path :: String
  name :: String
  path :: Option<String>
end

pub struct RepositoryManifests do
  package_json :: List<PackageManifest>
  pnpm_packages :: List<String>
  swift_targets :: List<SwiftTarget>
  xcode_projects :: List<String>
end

pub struct ServiceMapping do
  service_id :: String
  include_globs :: List<String>
  exclude_globs :: List<String>
end

pub struct ServiceProposal do
  mapping :: ServiceMapping
  matches_observed_service :: Bool
end

pub type ServiceScope do
  WholeRepository
  MappedScope(List<PathGlob>, List<PathGlob>)
end

fn valid_service_id(id :: String) -> Bool do
  String.length(id) <= 1024 && String.trim(id) != "" && !String.contains(id, "\0")
end

pub fn compile_scope(mapping :: Option<ServiceMapping>) -> ServiceScope!String do
  case mapping do
    None -> Ok(WholeRepository)
    Some(value) ->
      if !valid_service_id(value.service_id)
        || List.length(value.include_globs) == 0
        || List.length(value.include_globs) + List.length(value.exclude_globs) > 512 do
        return Err("Invalid service mapping")
      end
      let include = for glob in value.include_globs do
        compile_glob(glob, false)?
      end
      let exclude = for glob in value.exclude_globs do
        compile_glob(glob, false)?
      end
      Ok(MappedScope(include, exclude))
  end
end

pub fn path_in_scope(scope :: ServiceScope, path :: String) -> Bool do
  valid_repo_path(path)
    && case scope do
      WholeRepository -> true
      MappedScope(include, exclude) ->
        List.any(include, fn glob -> matches_glob(glob, path) end)
          && !List.any(exclude, fn glob -> matches_glob(glob, path) end)
    end
end

fn compare_text(left :: String, right :: String) -> Int do
  if left < right do
    -1
  else if left == right do
    0
  else
    1
  end
end

fn workspace_mappings(packages :: List<WorkspacePackage>) -> List<ServiceMapping>!String do
  let entries = for package in packages do
    (package.name, directory_glob(package.directory)?)
  end
  let directories = Map.from_list(entries)
  if Map.size(directories) != List.length(packages) do
    return Err("Duplicate workspace package name")
  end
  let mappings = for package in packages do
    let own = Map.get(directories, package.name)
    let local = List.filter(package.dependencies,
      fn name -> name != package.name && Map.has_key(directories, name) end)
    let dependencies = for name in List.sort(local, compare_text) do
      Map.get(directories, name)
    end
    ServiceMapping {
      service_id: package.name,
      include_globs: [own] ++ dependencies,
      exclude_globs: []
    }
  end
  Ok(mappings)
end

fn swift_mapping(target :: SwiftTarget) -> ServiceMapping!String do
  if !valid_literal_path(target.manifest_path)
    || List.last(String.split(target.manifest_path, "/")) != "Package.swift" do
    return Err("Invalid Package.swift path")
  end
  let relative = case target.path do
    Some(".") -> ""
    Some(path) ->
      if !valid_literal_path(path) do
        return Err("Invalid Swift target path")
      end
      path
    None ->
      if !valid_literal_path(target.name) || String.contains(target.name, "/") do
        return Err("Invalid Swift target name")
      end
      "Sources/#{target.name}"
  end
  let base = parent_directory(target.manifest_path)
  let directory = String.join(List.filter([base, relative], fn part -> part != "" end), "/")
  Ok(ServiceMapping {
    service_id: target.name,
    include_globs: [directory_glob(directory)?],
    exclude_globs: []
  })
end

fn xcode_mapping(path :: String) -> ServiceMapping!String do
  if !valid_literal_path(path) || !String.ends_with(path, ".xcodeproj") do
    return Err("Invalid Xcode project directory")
  end
  let project = List.last(String.split(path, "/"))
  let name = String.slice(project, 0, String.length(project) - String.length(".xcodeproj"))
  let glob = directory_glob(parent_directory(path))?
  Ok(ServiceMapping { service_id: name, include_globs: [glob], exclude_globs: [] })
end

pub fn detect_services(manifests :: RepositoryManifests,
  observed_services :: List<String>) -> List<ServiceProposal>!String do
  let count = List.length(manifests.package_json)
    + List.length(manifests.swift_targets)
    + List.length(manifests.xcode_projects)
  if count > 512 || List.length(observed_services) > 512 do
    return Err("Service detection exceeds the input count limit")
  end
  if !List.all(observed_services, valid_service_id) do
    return Err("Invalid observed service ID")
  end
  let workspace = workspace_mappings(workspace_packages(manifests.package_json,
    manifests.pnpm_packages)?)?
  let swift = for target in manifests.swift_targets do
    swift_mapping(target)?
  end
  let xcode = for path in manifests.xcode_projects do
    xcode_mapping(path)?
  end
  let mappings = workspace ++ swift ++ xcode
  let ids = List.map(mappings, fn mapping -> mapping.service_id end)
  if !List.all(ids, valid_service_id) do
    return Err("Invalid detected service ID")
  end
  if Set.size(Set.from_list(ids)) != List.length(mappings) do
    return Err("Duplicate detected service ID")
  end
  let observed = Set.from_list(observed_services)
  let sorted = List.sort(mappings,
    fn left, right -> compare_text(left.service_id, right.service_id) end)
  Ok(List.map(sorted,
    fn mapping -> ServiceProposal {
      mapping: mapping,
      matches_observed_service: Set.contains(observed, mapping.service_id)
    } end))
end
