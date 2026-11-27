from Bindings.Archive import open, push, close

# Supply origins from trusted configuration. Plain HTTP serves loopback fixtures.
pub struct ArchiveOrigins do
  api :: String
  download :: String
end

# The caller approves and authenticates the generated GET for this repository.
pub type AuthorizeArchiveRequest = Fun(Int) -> Bool

fn valid_origins(origins :: ArchiveOrigins) -> Bool do
  let loopback = ~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/
  (origins.api == "https://api.github.com" && origins.download == "https://codeload.github.com")
    || (origins.api != origins.download
      && Regex.is_match(loopback, origins.api)
      && Regex.is_match(loopback, origins.download))
end

fn redirect_location(origins :: ArchiveOrigins,
  owner :: String,
  repo :: String,
  sha :: String,
  authorize :: AuthorizeArchiveRequest) -> String!String do
  let request = Http.build(:get, "#{origins.api}/repos/#{owner}/#{repo}/tarball/#{sha}")
  if request == 0 do
    return Err("ARCHIVE_REDIRECT_TRANSPORT")
  end
  if !authorize(request) do
    Http.cancel(request)
    return Err("ARCHIVE_REQUEST_DENIED")
  end
  let response = case request
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("User-Agent", "Bind")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.max_response_bytes(65536)
    |> Http.send() do
    Ok(response) -> response
    Err(_) -> return Err("ARCHIVE_REDIRECT_TRANSPORT")
  end
  if response.status != 302 do
    return Err("ARCHIVE_REDIRECT_STATUS")
  end
  if !Map.has_key(response.headers, "location") do
    return Err("ARCHIVE_REDIRECT_LOCATION")
  end
  let location = Map.get(response.headers, "location")
  if !String.starts_with(location, "#{origins.download}/")
    || !Regex.is_match(~r/\A[\x21-\x22\x24-\x5B\x5D-\x7E]+\z/, location) do
    return Err("ARCHIVE_REDIRECT_LOCATION")
  end
  Ok(location)
end

fn stream_archive(location :: String, handle :: Int, on_started :: Fun(Int) -> ()) -> ()!String do
  let request = Http.build(:get, location)
    |> Http.header("Accept-Encoding", "identity")
    |> Http.header("User-Agent", "Bind")
    |> Http.max_redirects(0)
    |> Http.timeout(120000)
    |> Http.stage_timeout(:body, 120000)
    |> Http.max_response_bytes(67108864)
    |> Http.track_stream(200)
  let stream = Http.stream_bytes(request, fn chunk do
    if push(handle, chunk) do
      "continue"
    else
      "stop"
    end
  end)
  if stream == 0 do
    return Err("ARCHIVE_DOWNLOAD_START")
  end
  on_started(stream)
  case Http.await_stream(stream) do
    Ok(_) -> Ok(())
    Err(error) ->
      if String.starts_with(error, "CANCELLED:") do
        Err("ARCHIVE_DOWNLOAD_CANCELLED")
      else if String.starts_with(error, "HTTP_STATUS:") do
        Err("ARCHIVE_DOWNLOAD_STATUS")
      else
        Err("ARCHIVE_DOWNLOAD_INTERRUPTED")
      end
  end
end

# on_started hands off the HTTP handle for cancellation and returns promptly.
# A successful result transfers ownership of the private checkout to the caller.
pub fn download_archive(origins :: ArchiveOrigins,
  owner :: String,
  repo :: String,
  sha :: String,
  scratch_parent :: Bytes,
  authorize :: AuthorizeArchiveRequest,
  on_started :: Fun(Int) -> ()) -> String!String do
  if !valid_origins(origins)
    || !Regex.is_match(~r/\A[A-Za-z0-9-]{1,39}\z/, owner)
    || !Regex.is_match(~r/\A[A-Za-z0-9_.-]{1,100}\z/, repo)
    || repo == "." || repo == ".."
    || !Regex.is_match(~r/\A[0-9a-fA-F]{40}\z/, sha) do
    return Err("ARCHIVE_INVALID_REQUEST")
  end
  let location = redirect_location(origins, owner, repo, sha, authorize)?
  let handle = open(scratch_parent)
  if handle == 0 do
    return Err("ARCHIVE_HANDLE_LIMIT")
  end
  case stream_archive(location, handle, on_started) do
    Ok(_) -> close(handle, true)
    Err(download_error) ->
      case close(handle, false) do
        Err(error) when error != "ARCHIVE_STREAM_ABORTED" -> Err(error)
        _ -> Err(download_error)
      end
  end
end
