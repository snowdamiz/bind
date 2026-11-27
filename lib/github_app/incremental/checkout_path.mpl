pub fn valid_relative_path(path :: String) -> Bool do
  let bytes = Bytes.from_utf8(path)
  if Bytes.length(bytes) > 4096 || Regex.is_match(~r/[\x00\\]/, path) do
    return false
  end
  case Bytes.get(bytes, 1) do
    Ok(58) -> return false
    _ -> ()
  end
  let parts = String.split(path, "/")
  List.length(parts) <= 64
    && List.all(parts,
      fn part -> part != ""
        && part != "."
        && part != ".."
        && Bytes.length(Bytes.from_utf8(part)) <= 255 end)
end

pub fn skipped_directory(part :: String) -> Bool do
  List.contains([
      "node_modules",
      "dist",
      "build",
      ".build",
      "pods",
      "carthage",
      "deriveddata",
      "vendor"
    ],
    String.to_lower(part))
end

pub fn source_name(name :: String) -> Bool do
  Regex.is_match(~r/\A(?s:.+)\.(?:ts|tsx|mts|cts|js|jsx|mjs|cjs|swift)\z/, name)
end

# Match mesh-archive's retained names and extensions, including its README stem rule.
fn retained_parts(parts :: List<String>) -> Bool do
  case parts do
    [name] ->
      name == "package.json"
        || name == "tsconfig.json"
        || name == "pnpm-workspace.yaml"
        || name == "Package.swift"
        || name == "bind.yaml"
        || String.to_lower(List.head(String.split(name, "."))) == "readme"
        || source_name(name)
    directory :: rest -> !skipped_directory(directory) && retained_parts(rest)
    [] -> false
  end
end

pub fn retained_path(path :: String) -> Bool do
  valid_relative_path(path) && retained_parts(String.split(path, "/"))
end

fn encode_path_byte(byte :: Int) -> String do
  if (byte >= 65 && byte <= 90)
    || (byte >= 97 && byte <= 122)
    || (byte >= 48 && byte <= 57)
    || byte == 45
    || byte == 46
    || byte == 47
    || byte == 95
    || byte == 126 do
    let ascii = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
    String.slice(ascii, byte - 32, byte - 31)
  else
    let hex = "0123456789ABCDEF"
    let high = byte / 16
    let low = byte % 16
    "%#{String.slice(hex, high, high + 1)}#{String.slice(hex, low, low + 1)}"
  end
end

pub fn encode_contents_path(path :: String) -> String do
  String.join(List.map(Bytes.to_list(Bytes.from_utf8(path)), encode_path_byte), "")
end
