pub type PathGlob do
  ExactPath(String)
  DirectoryTree(String, Bool)
  WildcardPath(Regex)
end

pub fn valid_repo_path(path :: String) -> Bool do
  path != ""
    && String.length(path) <= 1024
    && !Regex.is_match(~r/(\A|\/)[.]{1,2}(\/|\z)|\A\/|\/\z|\/\/|\A[A-Za-z]:|[\\\x00]/, path)
    && List.length(String.split(path, "/")) <= 64
end

fn has_wildcard(path :: String) -> Bool do
  String.contains(path, "*") || String.contains(path, "?")
end

fn unsupported_glob(path :: String) -> Bool do
  Regex.is_match(~r/[\[\]{}]|[@+?!*]\(/, path)
end

pub fn valid_literal_path(path :: String) -> Bool do
  valid_repo_path(path) && !has_wildcard(path) && !unsupported_glob(path)
end

pub fn parent_directory(path :: String) -> String do
  let parts = String.split(path, "/")
  String.join(List.take(parts, List.length(parts) - 1), "/")
end

pub fn directory_glob(directory :: String) -> String!String do
  if directory == "" do
    return Ok("**")
  end
  let glob = "#{directory}/**"
  if !valid_literal_path(directory) || !valid_repo_path(glob) do
    return Err("Invalid service directory")
  end
  Ok(glob)
end

fn segment_regex(segment :: String) -> String do
  let chars = for char in String.split(segment, "") do
    case char do
      "*" -> "[^/]*"
      "?" -> "[^/]"
      _ ->
        if char != "" && String.contains(".+()^$|", char) do
          "\\" <> char
        else
          char
        end
    end
  end
  String.join(chars, "")
end

fn path_regex(parts :: List<String>, match_directory :: Bool) -> String do
  case parts do
    [] -> ""
    ["**"] -> "(?s:.*)"
    "**" :: "**" :: rest -> path_regex(["**"] ++ rest, match_directory)
    "**" :: rest -> "(?:[^/]+/)*" <> path_regex(rest, match_directory)
    [part] -> segment_regex(part)
    [part, "**"] when match_directory -> segment_regex(part) <> "(?:/(?s:.*))?"
    part :: "**" :: "**" :: rest -> path_regex([part, "**"] ++ rest, match_directory)
    part :: rest -> segment_regex(part) <> "/" <> path_regex(rest, match_directory)
  end
end

pub fn compile_glob(glob :: String, match_directory :: Bool) -> PathGlob!String do
  if !valid_repo_path(glob) || unsupported_glob(glob) do
    return Err("Invalid repository glob")
  end
  if !has_wildcard(glob) do
    return Ok(ExactPath(glob))
  end
  if glob == "**" do
    return Ok(DirectoryTree("", match_directory))
  end
  if String.ends_with(glob, "/**") do
    let directory = String.slice(glob, 0, String.length(glob) - 3)
    if !has_wildcard(directory) do
      return Ok(DirectoryTree(directory, match_directory))
    end
  end
  let regex = Regex.compile("\\A" <> path_regex(String.split(glob, "/"), match_directory) <> "\\z")?
  Ok(WildcardPath(regex))
end

pub fn matches_glob(glob :: PathGlob, path :: String) -> Bool do
  case glob do
    ExactPath(exact) -> path == exact
    DirectoryTree(directory, match_directory) ->
      directory == ""
        || (match_directory && path == directory)
        || String.starts_with(path, "#{directory}/")
    WildcardPath(regex) -> Regex.is_match(regex, path)
  end
end
