from GitBlob import matches_git_blob, valid_git_sha
from RecordJson import JsonValue, parse_json_value

pub type Contents do
  FileBytes(Bytes)
  Omitted
  IdentityMismatch
end

fn field(fields :: List<(String, JsonValue)>, key :: String) -> Option<JsonValue>!String do
  case List.filter(fields, fn member -> Tuple.first(member) == key end) do
    [] -> Ok(None)
    [(_, value)] -> Ok(Some(value))
    _ -> Err("duplicate contents field #{key}")
  end
end

fn string_field(fields :: List<(String, JsonValue)>, key :: String) -> String!String do
  case field(fields, key)? do
    Some(JsonString(value)) -> Ok(value)
    _ -> Err("invalid contents field #{key}")
  end
end

fn file_size(fields :: List<(String, JsonValue)>) -> Int!String do
  case field(fields, "size")? do
    Some(JsonNumber(token)) when Regex.is_match(~r/\A[0-9]+\z/, token) ->
      Option.ok_or(String.to_int(token), "invalid contents size")
    _ -> Err("invalid contents size")
  end
end

pub fn verify_contents(body :: String,
  path :: String,
  expected_blob :: Option<String>) -> Contents!String do
  let fields = case parse_json_value(body)? do
    JsonArray(_) ->
      if Option.is_none(expected_blob) do
        return Ok(Omitted)
      end
      return Ok(IdentityMismatch)
    JsonObject(members) -> members
    _ -> return Err("invalid contents object")
  end
  if string_field(fields, "path")? != path do
    return Ok(IdentityMismatch)
  end
  case string_field(fields, "type")? do
    "dir" | "symlink" | "submodule" -> return Ok(Omitted)
    "file" -> ()
    _ -> return Err("unsupported contents file type")
  end
  # The Contents API may label submodules as files.
  case field(fields, "submodule_git_url")? do
    None | Some(JsonNull) -> ()
    Some(_) -> return Ok(Omitted)
  end
  let sha = string_field(fields, "sha")?
  if !valid_git_sha(sha) || Option.unwrap_or(expected_blob, sha) != sha do
    return Ok(IdentityMismatch)
  end
  let size = file_size(fields)?
  if size > 1048576 do
    return Ok(Omitted)
  end
  if string_field(fields, "encoding")? != "base64" do
    return Err("invalid contents encoding")
  end
  let encoded = string_field(fields, "content")?
  let bytes = Bytes.from_base64(String.replace(String.replace(encoded, "\r", ""), "\n", ""))?
  if Bytes.length(bytes) != size do
    return Err("contents length does not match its declared size")
  end
  if !matches_git_blob(bytes, sha) do
    return Ok(IdentityMismatch)
  end
  Ok(FileBytes(bytes))
end
