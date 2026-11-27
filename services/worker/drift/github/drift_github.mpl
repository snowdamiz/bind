from CheckoutPath import valid_relative_path
from GithubAttempt import GithubAttempt, GithubOutcome, GithubStep, run_github_attempt
from GithubBudgetPolicy import GithubWork
from IncrementalCheckout import RepositoryScope
from RecordJson import JsonValue, parse_json_value

pub struct DriftPull do
  repository :: RepositoryScope
  number :: Int
  expected_head :: Option<String>
end

pub struct DriftRevision do
  repository_id :: Option<Int>
  sha :: String
  ref_name :: String
end

pub struct DriftPullFence do
  pull :: DriftPull
  head :: DriftRevision
  base :: DriftRevision
  base_full_name :: String
  changed_files :: Int
end

pub type DriftFileStatus do
  Added
  Removed
  Modified
  Renamed
  Copied
  Changed
  Unchanged
end

pub struct DriftFile do
  filename :: String
  status :: DriftFileStatus
  previous_filename :: Option<String>
end

pub struct DriftSnapshot do
  fence :: DriftPullFence
  merge_base_sha :: Option<String>
  files :: List<DriftFile>
end

pub type DriftPullResult<T> do
  DriftCurrent(T)
  DriftClosed
  DriftSuperseded
  DriftChanged
end

# Bind to the same authorized repository grant throughout the attempt. Each call
# sends one bounded, repository-relative GET with redirects disabled and retains
# the response status and headers for GithubAttempt.
pub type DriftGithubGet = Fun(RepositoryScope, String, Int) -> HttpResponse!String

struct FilePages do
  fence :: DriftPullFence
  merge_base :: Option<String>
  page :: Int
  seen :: Set<String>
  pages :: List<List<DriftFile>>
end

type DriftReadState do
  DriftReadStart
  AwaitPull
  AwaitMergeBase(DriftPullFence, Int)
  AwaitFiles(FilePages)
  AwaitStablePull(DriftPullFence, Option<DriftSnapshot>)
  RecheckStart(DriftPullFence)
end

fn valid_sha(sha :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha) && sha != "0000000000000000000000000000000000000000"
end

fn valid_pull(pull :: DriftPull) -> Bool do
  let valid_head = case pull.expected_head do
    Some(sha) -> valid_sha(sha)
    None -> true
  end
  pull.repository.installation_id > 0 && pull.repository.repository_id > 0 && pull.number > 0 && valid_head
end

fn pull_path(pull :: DriftPull) -> String do
  "/pulls/#{pull.number}"
end

fn pull_request(pull :: DriftPull, get :: DriftGithubGet) -> Fun() -> HttpResponse!String do
  request(pull, get, pull_path(pull), 2097152)
end

fn request(pull :: DriftPull, get :: DriftGithubGet, path :: String, limit :: Int) -> Fun() -> HttpResponse!String do
  fn ->
    let reply = Result.map_err(get(pull.repository, path, limit), fn _ -> "GitHub drift transport failed" end)?
    if Bytes.length(reply.body_bytes) > limit || Bytes.length(Bytes.from_utf8(reply.body)) > limit do
      Err("GitHub drift response exceeds byte limit")
    else
      Ok(reply)
    end
  end
end

fn required_response(response :: Option<HttpResponse>) -> HttpResponse!String do
  Option.ok_or(response, "missing GitHub drift response")
end

fn response_json(response :: HttpResponse) -> JsonValue!String do
  if response.status != 200 do
    return Err("GitHub drift HTTP #{response.status}")
  end
  Result.map_err(parse_json_value(response.body), fn _ -> "invalid GitHub drift JSON" end)
end

fn optional_field(value :: JsonValue, key :: String) -> Option<JsonValue>!String do
  case value do
    JsonObject(members) ->
      case List.filter(members, fn member -> Tuple.first(member) == key end) do
        [] -> Ok(None)
        [(_, field)] -> Ok(Some(field))
        _ -> Err("duplicate GitHub drift field #{key}")
      end
    _ -> Err("invalid GitHub drift object")
  end
end

fn field(value :: JsonValue, key :: String) -> JsonValue!String do
  Option.ok_or(optional_field(value, key)?, "missing GitHub drift field #{key}")
end

fn string_field(value :: JsonValue, key :: String) -> String!String do
  case field(value, key)? do
    JsonString(text) -> Ok(text)
    _ -> Err("invalid GitHub drift field #{key}")
  end
end

fn int_field(value :: JsonValue, key :: String) -> Int!String do
  case field(value, key)? do
    JsonNumber(token) ->
      Option.ok_or(String.to_int(token), "invalid GitHub drift integer #{key}")
    _ -> Err("invalid GitHub drift integer #{key}")
  end
end

fn sha_field(value :: JsonValue) -> String!String do
  let sha = string_field(value, "sha")?
  if valid_sha(sha) do
    Ok(sha)
  else
    Err("invalid GitHub drift commit SHA")
  end
end

fn revision(value :: JsonValue, repository_id :: Option<Int>) -> DriftRevision!String do
  let ref_name = string_field(value, "ref")?
  if ref_name == "" || Bytes.length(Bytes.from_utf8(ref_name)) > 1024 || Regex.is_match(~r/[\x00-\x20\x7f]/, ref_name) do
    return Err("invalid GitHub drift ref")
  end
  Ok(DriftRevision { repository_id: repository_id, sha: sha_field(value)?, ref_name: ref_name })
end

fn pull_metadata(response :: HttpResponse, pull :: DriftPull) -> DriftPullResult<DriftPullFence>!String do
  let value = response_json(response)?
  let base = field(value, "base")?
  let base_repo = field(base, "repo")?
  let base_id = int_field(base_repo, "id")?
  if int_field(value, "number")? != pull.number || base_id != pull.repository.repository_id do
    return Err("GitHub drift pull identity mismatch")
  end
  let base_full_name = string_field(base_repo, "full_name")?
  if !Regex.is_match(~r/\A[A-Za-z0-9-]{1,39}\/[A-Za-z0-9_.-]{1,100}\z/, base_full_name) do
    return Err("invalid GitHub drift repository name")
  end
  let base_revision = revision(base, Some(base_id))?
  let head = field(value, "head")?
  let head_id = case field(head, "repo")? do
    JsonNull -> None
    head_repo ->
      let id = int_field(head_repo, "id")?
      if id <= 0 do
        return Err("invalid GitHub drift head repository")
      end
      Some(id)
  end
  let head_revision = revision(head, head_id)?
  case string_field(value, "state")? do
    "closed" -> return Ok(DriftClosed)
    "open" -> ()
    _ -> return Err("invalid GitHub drift pull state")
  end
  case pull.expected_head do
    Some(expected) when expected != head_revision.sha -> return Ok(DriftSuperseded)
    _ -> ()
  end
  let changed_files = int_field(value, "changed_files")?
  if changed_files < 0 do
    return Err("invalid GitHub drift changed-file count")
  end
  Ok(DriftCurrent(DriftPullFence {
    pull: %{pull | expected_head: Some(head_revision.sha)},
    head: head_revision,
    base: base_revision,
    base_full_name: base_full_name,
    changed_files: changed_files
  }))
end

fn same_revision(current :: DriftRevision, expected :: DriftRevision) -> Bool do
  current.repository_id == expected.repository_id && current.sha == expected.sha && current.ref_name == expected.ref_name
end

fn verify_fence(response :: HttpResponse, expected :: DriftPullFence,
  snapshot :: Option<DriftSnapshot>) -> DriftPullResult<Option<DriftSnapshot>>!String do
  case pull_metadata(response, expected.pull)? do
    DriftClosed -> Ok(DriftClosed)
    DriftSuperseded -> Ok(DriftSuperseded)
    DriftChanged -> Ok(DriftChanged)
    DriftCurrent(current) ->
      if same_revision(current.head, expected.head) && same_revision(current.base, expected.base)
        && current.base_full_name == expected.base_full_name && current.changed_files == expected.changed_files do
        Ok(DriftCurrent(snapshot))
      else
        Ok(DriftChanged)
      end
  end
end

fn scoped_api_url(url :: String, fence :: DriftPullFence, path :: String) -> Bool do
  url == "https://api.github.com/repositories/#{fence.pull.repository.repository_id}#{path}"
    || url == "https://api.github.com/repos/#{fence.base_full_name}#{path}"
end

fn compare_path(fence :: DriftPullFence) -> String do
  "/compare/#{fence.base.sha}...#{fence.head.sha}"
end

fn compare_merge_base(response :: HttpResponse, fence :: DriftPullFence) -> Option<String>!String do
  if response.status == 404 do
    return Ok(None)
  end
  let value = response_json(response)?
  let url = string_field(value, "url")?
  let path = compare_path(fence)
  if !scoped_api_url(url, fence, path) do
    return Err("GitHub drift compare identity mismatch")
  end
  if sha_field(field(value, "base_commit")?)? != fence.base.sha do
    return Err("GitHub drift compare base mismatch")
  end
  let merge_base = sha_field(field(value, "merge_base_commit")?)?
  let consistent = case string_field(value, "status")? do
    "ahead" -> merge_base == fence.base.sha && fence.head.sha != fence.base.sha
    "behind" -> merge_base == fence.head.sha && fence.head.sha != fence.base.sha
    "diverged" -> merge_base != fence.base.sha && merge_base != fence.head.sha
    _ -> false
  end
  if !consistent do
    return Err("inconsistent GitHub drift merge base")
  end
  Ok(Some(merge_base))
end

fn file_status(file :: JsonValue) -> DriftFileStatus!String do
  case string_field(file, "status")? do
    "added" -> Ok(Added)
    "removed" -> Ok(Removed)
    "modified" -> Ok(Modified)
    "renamed" -> Ok(Renamed)
    "copied" -> Ok(Copied)
    "changed" -> Ok(Changed)
    "unchanged" -> Ok(Unchanged)
    _ -> Err("invalid GitHub drift file status")
  end
end

fn decode_file(file :: JsonValue) -> DriftFile!String do
  let filename = string_field(file, "filename")?
  if !valid_relative_path(filename) do
    return Err("invalid GitHub drift filename")
  end
  let status = file_status(file)?
  let previous = case (status, optional_field(file, "previous_filename")?) do
    (Renamed | Copied, Some(JsonString(path))) when path != filename && valid_relative_path(path) -> Some(path)
    (Renamed, _) | (_, Some(_)) -> return Err("invalid GitHub drift previous filename")
    (_, None) -> None
  end
  Ok(DriftFile { filename: filename, status: status, previous_filename: previous })
end

fn page_query(page :: Int) -> String do
  "?per_page=100&page=#{page}"
end

fn link_page(relation :: String, page :: Int, last :: Int) -> Int do
  case relation do
    "next" when page < last -> page + 1
    "prev" when page > 1 -> page - 1
    "first" -> 1
    "last" -> last
    _ -> 0
  end
end

fn validate_file_links(response :: HttpResponse, fence :: DriftPullFence, page :: Int, last :: Int) -> Unit!String do
  let links = if Map.has_key(response.headers, "link") do
    String.split(Map.get(response.headers, "link"), ",")
  else
    []
  end
  let route = pull_path(fence.pull) <> "/files"
  let relations = for entry in links do
    let captures = Option.ok_or(Regex.captures(~r/\A<([^>]+)>;\s*rel="(next|prev|first|last)"\z/,
      String.trim(entry)), "invalid GitHub drift file link")?
    let target = List.get(captures, 1)
    let relation = List.get(captures, 2)
    let expected = link_page(relation, page, last)
    let query = page_query(expected)
    let reordered = "?page=#{expected}&per_page=100"
    if expected == 0 || !(scoped_api_url(target, fence, route <> query) || scoped_api_url(target, fence, route <> reordered)) do
      return Err("inconsistent GitHub drift file link")
    end
    relation
  end
  if Set.size(Set.from_list(relations)) != List.length(relations)
    || (page < last && !List.contains(relations, "next")) do
    return Err("incomplete GitHub drift file links")
  end
  Ok(())
end

fn request_files(get :: DriftGithubGet, state :: FilePages) -> GithubStep<DriftReadState, DriftPullResult<Option<DriftSnapshot>>> do
  let pull = state.fence.pull
  GithubRequest(AwaitFiles(state), request(pull, get, pull_path(pull) <> "/files" <> page_query(state.page), 8388608))
end

fn begin_files(get :: DriftGithubGet, fence :: DriftPullFence, merge_base :: Option<String>) -> GithubStep<DriftReadState, DriftPullResult<Option<DriftSnapshot>>> do
  request_files(get, FilePages { fence: fence, merge_base: merge_base, page: 1, seen: Set.new(), pages: [] })
end

fn finish_page(response :: HttpResponse, get :: DriftGithubGet, state :: FilePages) -> GithubStep<DriftReadState, DriftPullResult<Option<DriftSnapshot>>>!String do
  let rows = case response_json(response)? do
    JsonArray(items) -> items
    _ -> return Err("invalid GitHub drift file page")
  end
  let remaining = state.fence.changed_files - (state.page - 1) * 100
  let expected = if remaining > 100 do 100 else remaining end
  if List.length(rows) != expected do
    return Err("incomplete GitHub drift file page")
  end
  let last = if state.fence.changed_files == 0 do 1 else (state.fence.changed_files + 99) / 100 end
  validate_file_links(response, state.fence, state.page, last)?
  let files = for row in rows do
    decode_file(row)?
  end
  let page_paths = Set.from_list(List.map(files, fn file -> file.filename end))
  let seen = Set.union(state.seen, page_paths)
  if Set.size(seen) != Set.size(state.seen) + List.length(files) do
    return Err("duplicate GitHub drift filename")
  end
  let pages = [files] ++ state.pages
  if state.page < last do
    return Ok(request_files(get, FilePages {
      fence: state.fence, merge_base: state.merge_base, page: state.page + 1, seen: seen, pages: pages
    }))
  end
  let snapshot = DriftSnapshot {
    fence: state.fence, merge_base_sha: state.merge_base, files: List.flatten(List.reverse(pages))
  }
  let pull = state.fence.pull
  Ok(GithubRequest(AwaitStablePull(state.fence, Some(snapshot)), pull_request(pull, get)))
end

fn request_merge_base(get :: DriftGithubGet, fence :: DriftPullFence, page :: Int) -> GithubStep<DriftReadState, DriftPullResult<Option<DriftSnapshot>>> do
  let path = compare_path(fence) <> "?per_page=1&page=#{page}"
  let limit = if page == 1 do 8388608 else 2097152 end
  GithubRequest(AwaitMergeBase(fence, page), request(fence.pull, get, path, limit))
end

fn drift_read_step(pull :: DriftPull, get :: DriftGithubGet,
  state :: DriftReadState, response :: Option<HttpResponse>) -> GithubStep<DriftReadState, DriftPullResult<Option<DriftSnapshot>>>!String do
  case state do
    DriftReadStart ->
      Ok(GithubRequest(AwaitPull, pull_request(pull, get)))
    AwaitPull ->
      case pull_metadata(required_response(response)?, pull)? do
        DriftClosed -> Ok(GithubDone(DriftClosed))
        DriftSuperseded -> Ok(GithubDone(DriftSuperseded))
        DriftChanged -> Ok(GithubDone(DriftChanged))
        DriftCurrent(fence) ->
          if fence.changed_files > 3000 do
            return Err("GitHub drift file count exceeds 3000")
          end
          if fence.base.sha == fence.head.sha do
            return Ok(begin_files(get, fence, Some(fence.base.sha)))
          end
          # GitHub puts the compare file payload only on the first page.
          Ok(request_merge_base(get, fence, 2))
      end
    AwaitMergeBase(fence, page) ->
      let reply = required_response(response)?
      if reply.status == 404 && page == 2 do
        return Ok(request_merge_base(get, fence, 1))
      end
      let merge_base = compare_merge_base(reply, fence)?
      Ok(begin_files(get, fence, merge_base))
    AwaitFiles(progress) -> finish_page(required_response(response)?, get, progress)
    AwaitStablePull(fence, snapshot) ->
      Ok(GithubDone(verify_fence(required_response(response)?, fence, snapshot)?))
    RecheckStart(fence) ->
      Ok(GithubRequest(AwaitStablePull(fence, None), pull_request(pull, get)))
  end
end

fn scoped_background(attempt :: GithubAttempt, pull :: DriftPull) -> Bool do
  case attempt.work do
    Background -> attempt.installation == pull.repository.installation_id
    Interactive -> false
  end
end

fn run_drift_request(database_url :: String, attempt :: GithubAttempt, pull :: DriftPull,
  get :: DriftGithubGet, initial :: DriftReadState) -> GithubOutcome<DriftPullResult<Option<DriftSnapshot>>>!String do
  if !valid_pull(pull) do
    return Err("invalid GitHub drift pull identity")
  end
  if !scoped_background(attempt, pull) do
    return Err("invalid GitHub drift attempt scope")
  end
  # Keep one governor specialization and pass the typed state through a closure.
  # The pinned compiler fails to lower the state sum directly across this generic boundary.
  run_github_attempt(database_url, attempt, fn -> initial end,
    fn state, response ->
      case drift_read_step(pull, get, state(), response)? do
        GithubDone(value) -> Ok(GithubDone(value))
        GithubRequest(next, thunk) -> Ok(GithubRequest(fn -> next end, thunk))
      end
    end)
end

pub fn read_drift_pull(database_url :: String, attempt :: GithubAttempt, pull :: DriftPull,
  get :: DriftGithubGet) -> GithubOutcome<DriftPullResult<DriftSnapshot>>!String do
  case run_drift_request(database_url, attempt, pull, get, DriftReadStart)? do
    GithubReschedule(at) -> Ok(GithubReschedule(at))
    GithubComplete(DriftClosed) -> Ok(GithubComplete(DriftClosed))
    GithubComplete(DriftSuperseded) -> Ok(GithubComplete(DriftSuperseded))
    GithubComplete(DriftChanged) -> Ok(GithubComplete(DriftChanged))
    GithubComplete(DriftCurrent(Some(snapshot))) -> Ok(GithubComplete(DriftCurrent(snapshot)))
    GithubComplete(DriftCurrent(None)) -> Err("missing GitHub drift snapshot")
  end
end

pub fn recheck_drift_pull(database_url :: String, attempt :: GithubAttempt, fence :: DriftPullFence,
  get :: DriftGithubGet) -> GithubOutcome<DriftPullResult<Unit>>!String do
  case run_drift_request(database_url, attempt, fence.pull, get, RecheckStart(fence))? do
    GithubReschedule(at) -> Ok(GithubReschedule(at))
    GithubComplete(DriftClosed) -> Ok(GithubComplete(DriftClosed))
    GithubComplete(DriftSuperseded) -> Ok(GithubComplete(DriftSuperseded))
    GithubComplete(DriftChanged) -> Ok(GithubComplete(DriftChanged))
    GithubComplete(DriftCurrent(_)) -> Ok(GithubComplete(DriftCurrent(())))
  end
end
