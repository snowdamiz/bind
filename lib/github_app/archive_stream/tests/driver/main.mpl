from ArchiveStream import ArchiveOrigins, download_archive
from Bindings.Archive import open, close

actor cancel_on_signal(stream :: Int, signal :: String) do
  case File.read(signal) do
    Ok(_) -> Http.cancel(stream)
    Err(_) ->
      Timer.sleep(10)
      cancel_on_signal(stream, signal)
  end
end

fn authorize(request :: Int) -> Bool do
  if Env.get("BIND_ARCHIVE_DENY", "") == "1" do
    return false
  end
  let _ = request
    |> Http.header("Authorization", "Bearer disposable-initial-token")
    |> Http.header("Cookie", "disposable-initial-session")
    |> Http.header("X-Scoped-Credential", "disposable-initial-header")
    |> Http.max_redirects(9)
  true
end

fn check_archive_slots(scratch :: Bytes, handles :: List<Int>) do
  if List.length(handles) == 32 do
    for handle in handles do
      let _ = close(handle, false)
    end
    return ()
  end
  let handle = open(scratch)
  if handle == 0 do
    panic("archive handle leaked")
  end
  check_archive_slots(scratch, List.append(handles, handle))
end

fn main() do
  let origins = ArchiveOrigins {
    api: Env.get("BIND_ARCHIVE_API", ""),
    download: Env.get("BIND_ARCHIVE_DOWNLOAD", "")
  }
  let scratch = Bytes.from_utf8(Env.get("BIND_ARCHIVE_SCRATCH", ""))
  let signal = Env.get("BIND_ARCHIVE_CANCEL_SIGNAL", "")
  let owner = Env.get("BIND_ARCHIVE_OWNER", "owner")
  let repo = Env.get("BIND_ARCHIVE_REPO", "repo.name")
  let sha = Env.get("BIND_ARCHIVE_SHA", "0123456789abcdef0123456789abcdef01234567")
  let count = if Env.get("BIND_ARCHIVE_REPEAT", "") == "1" do 34 else 1 end
  for _ in 0..count do
    let result = download_archive(origins, owner, repo, sha, scratch, authorize, fn stream do
      if signal != "" do
        let _ = spawn(cancel_on_signal, stream, signal)
      end
    end)
    case result do
      Ok(checkout) -> println("ok #{checkout}")
      Err(error) -> println("err #{error}")
    end
  end
  if count > 1 do
    check_archive_slots(scratch, [])
  end
end
