from Guard import GuardValue
from Guard.Text import denied_path
from RecordJson import JsonValue, parse_json_value

pub struct ProfileFiles do
  readme :: Option<Bytes>
  npm :: Option<Bytes>
  swift :: Option<Bytes>
end

fn digest(file :: Option<Bytes>) -> String do
  case file do
    Some(bytes) -> Crypto.sha256_hex(bytes)
    None -> "-"
  end
end

pub fn source_hash(files :: ProfileFiles) -> String do
  let hashes = [digest(files.readme), digest(files.npm), digest(files.swift)]
  Crypto.sha256_hex(Bytes.from_utf8(String.join(hashes, ":")))
end

fn text(file :: Option<Bytes>, limit :: Int) -> String do
  case file do
    Some(bytes) when Bytes.length(bytes) <= limit ->
      case Bytes.to_utf8(bytes) do
        Ok(value) -> value
        Err(_) -> ""
      end
    _ -> ""
  end
end

fn bounded_text(value :: String, limit :: Int) -> String do
  String.slice(Regex.replace(~r/[\x00-\x08\x0b-\x1f\x7f]/, value, " "), 0, limit)
end

fn valid_package_name(name :: String) -> Bool do
  Regex.is_match(~r/\A(?:@[A-Za-z0-9][A-Za-z0-9_.-]{0,38}\/)?[A-Za-z0-9][A-Za-z0-9_.-]{0,39}\z/, name)
end

fn names(entries :: List<String>) -> List<GuardValue> do
  let valid = List.filter(entries, valid_package_name)
  let sorted = List.sort(Set.to_list(Set.from_list(valid)),
    fn a, b -> if a < b do -1 else if a == b do 0 else 1 end end)
  List.map(List.take(sorted, 40), fn name -> TextValue(name) end)
end

fn metadata(name :: String, description :: String, dependencies :: List<String>) -> GuardValue do
  ObjectValue([
    ("name", TextValue(bounded_text(name, 100))),
    ("description", TextValue(bounded_text(description, 500))),
    ("dependencies", ArrayValue(names(dependencies)))
  ])
end

fn optional_text(fields :: Map<String, JsonValue>, name :: String) -> String do
  if !Map.has_key(fields, name) do
    return ""
  end
  case Map.get(fields, name) do
    JsonString(value) -> value
    _ -> ""
  end
end

fn dependency_keys(fields :: Map<String, JsonValue>, key :: String) -> List<String> do
  if !Map.has_key(fields, key) do
    return []
  end
  case Map.get(fields, key) do
    JsonObject(pairs) -> List.map(pairs, fn((name, _)) -> name end)
    _ -> []
  end
end

fn npm_metadata(source :: String) -> GuardValue do
  case parse_json_value(source) do
    Ok(JsonObject(pairs)) ->
      let fields = Map.from_list(pairs)
      metadata(optional_text(fields, "name"), optional_text(fields, "description"),
        dependency_keys(fields, "dependencies") ++ dependency_keys(fields, "devDependencies")
        ++ dependency_keys(fields, "peerDependencies") ++ dependency_keys(fields, "optionalDependencies"))
    _ -> NullValue
  end
end

fn swift_dependency(fragment :: String) -> List<String> do
  case Regex.captures(~r/\A\s*(?:name\s*:\s*"([A-Za-z0-9_.-]+)"\s*,\s*)?(?:url|path|id)\s*:\s*"([^"\\\r\n]{1,256})"\s*[,)]/, fragment) do
    None -> []
    Some(parts) ->
      let name = List.get(parts, 1)
      let locator = List.get(parts, 2)
      let parts = String.split(locator, "/")
      let leaf = List.get(parts, List.length(parts) - 1)
      [if name != "" do name else Regex.replace(~r/\.git\z/, leaf, "") end]
  end
end

fn swift_metadata(source :: String) -> GuardValue do
  if source == "" do
    return NullValue
  end
  let package = Regex.captures(~r/\bPackage\s*\(\s*name\s*:\s*"([A-Za-z0-9_. -]{1,100})"/, source)
  let name = case package do
    Some(parts) -> List.get(parts, 1)
    None -> ""
  end
  let calls = List.drop(Regex.split(~r/\.package\s*\(/, source), 1)
  let dependencies = List.flat_map(List.take(calls, 200), swift_dependency)
  metadata(name, "", dependencies)
end

fn route_suffix(file :: String) -> Option<String> do
  let next_app = ~r/\A(?:src\/)?app\/(?:(.*)\/)?(?:page|route)\.(?:tsx?|jsx?)\z/
  let svelte = ~r/\Asrc\/routes\/(?:(.*)\/)?\+(?:page(?:\.server)?|server)\.(?:js|ts)\z/
  case Regex.captures(next_app, file) do
    Some(parts) -> return Some(List.get(parts, 1))
    None -> ()
  end
  case Regex.captures(svelte, file) do
    Some(parts) -> return Some(List.get(parts, 1))
    None -> ()
  end
  let page = ~r/\A(?:src\/)?(?:pages|routes)\/(.+)\.(?:tsx?|jsx?)\z/
  case Regex.captures(page, file) do
    Some(parts) ->
      let stem = List.get(parts, 1)
      Some(Regex.replace(~r/(?:\A|\/)index\z/, stem, ""))
    None -> None
  end
end

fn indexed_route(file :: String) -> Option<String> do
  if denied_path(file) do
    return None
  end
  let suffix = case route_suffix(file) do
    Some(path) -> path
    None -> return None
  end
  let segments = List.filter(String.split(suffix, "/"),
    fn segment -> segment != "" && !Regex.is_match(~r/\A\([A-Za-z0-9_-]+\)\z/, segment) end)
  let args = ~r/\A(?:\[\[(?:\.\.\.)?[A-Za-z][A-Za-z0-9_]*\]\]|\[(?:\.\.\.)?[A-Za-z][A-Za-z0-9_]*\])\z/
  let path_segments = for segment in segments do
    if Regex.is_match(args, segment) do
      ":param"
    else if Regex.is_match(~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,39}\z/, segment) do
      segment
    else
      return None
    end
  end
  let route = "/" <> String.join(path_segments, "/")
  if String.length(route) <= 120 do Some(route) else None end
end

fn distinct_routes(values :: List<Option<String>>, limit :: Int) -> List<String> do
  let accumulator = List.reduce(values, (Set.new(), []), fn((seen, paths), item) ->
    case item do
      Some(path) when List.length(paths) < limit && !Set.contains(seen, path) ->
        (Set.add(seen, path), [path] ++ paths)
      _ -> (seen, paths)
    end
  end)
  let (_, paths) = accumulator
  List.reverse(paths)
end

pub fn indexed_routes(files :: List<String>) -> List<String> do
  distinct_routes(List.map(files, indexed_route), 100)
end

pub fn observed_routes(paths :: List<String>) -> List<String> do
  let safe_path = ~r/\A(?:\/|(?:\/[a-zA-Z][a-zA-Z_-]*(?:[0-9]{1,2})?)+)\z/
  distinct_routes(List.map(List.take(paths, 50), fn path ->
    if String.length(path) <= 120 && Regex.is_match(safe_path, path) do Some(path) else None end
  end), 50)
end

pub fn evidence_value(files :: ProfileFiles, routes :: List<String>) -> GuardValue do
  JsonText(ObjectValue([
    ("readme", CodeSnippet("README.md", bounded_text(text(files.readme, 1_048_576), 6_000))),
    ("package_json", npm_metadata(text(files.npm, 65_536))),
    ("package_swift", swift_metadata(text(files.swift, 65_536))),
    ("routes", ArrayValue(List.map(routes, fn path -> TextValue(path) end)))
  ]))
end
