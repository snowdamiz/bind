from Bindings.Archive import open, close
from Transport import read_request, stream_archive

fn matches_archive_path(path :: String, owner :: String, repo :: String, sha :: String) -> Bool do
  case String.split(path, "/") do
    ["https:", "", "codeload.github.com", target_owner, target_repo, "legacy.tar.gz", target_sha] ->
      String.to_lower(target_owner) == String.to_lower(owner)
        && String.to_lower(target_repo) == String.to_lower(repo)
        && target_sha == sha
    _ -> false
  end
end

fn valid_location(location :: String, owner :: String, repo :: String, sha :: String) -> Bool do
  if !Regex.is_match(~r/\A[!-~]{1,4096}\z/, location) do
    return false
  end
  case String.split(location, "?") do
    [path] -> matches_archive_path(path, owner, repo, sha)
    [path, query] -> matches_archive_path(path, owner, repo, sha)
      && Regex.is_match(~r/\Atoken=(?:[A-Za-z0-9._~+\/-]|%[0-9A-Fa-f]{2})+=*\z/, query)
    _ -> false
  end
end

fn unpack(location :: String, staging :: String) -> String!String do
  let handle = open(Bytes.from_utf8(staging))
  if handle == 0 do
    return Err("ARCHIVE_HANDLE_LIMIT")
  end
  case stream_archive(handle, Bytes.from_utf8(location)) do
    "" -> close(handle, true)
    "TARBALL_ARCHIVE_PUSH" -> close(handle, false)
    code ->
      let _ = close(handle, false)
      Err(code)
  end
end

fn fetch(staging :: String, request :: String) -> String!String do
  case String.split(request, "\n") do
    ["302", repository_id, owner, repo, sha, location, ""] ->
      if !Regex.is_match(~r/\A[1-9][0-9]{0,18}\z/, repository_id)
        || Option.unwrap_or(String.to_int(repository_id), 0) <= 0
        || !Regex.is_match(~r/\A[A-Za-z0-9-]{1,100}\z/, owner)
        || !Regex.is_match(~r/\A[A-Za-z0-9._-]{1,100}\z/, repo)
        || repo == "."
        || repo == ".."
        || !Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha)
        || sha == "0000000000000000000000000000000000000000" do
        return Err("TARBALL_INPUT")
      end
      if !valid_location(location, owner, repo, sha) do
        return Err("TARBALL_LOCATION")
      end
      let checkout = unpack(location, staging)?
      let directory = List.last(String.split(checkout, "/"))
      Ok(Json.encode(json {
        repository_id: repository_id,
        commit_sha: sha,
        checkout_directory: directory
      }))
    _ -> Err("TARBALL_INPUT")
  end
end

fn run() -> String!String do
  case Env.args() do
    [_, staging] when String.starts_with(staging, "/")
      && Bytes.length(Bytes.from_utf8(staging)) <= 4096 ->
      fetch(staging, read_request()?)
    _ -> Err("TARBALL_INPUT")
  end
end

fn main() do
  case run() do
    Ok(receipt) -> println(receipt)
    Err(code) ->
      IO.eprintln(code)
      Process.exit(1)
  end
end
