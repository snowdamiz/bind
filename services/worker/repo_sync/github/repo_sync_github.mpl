from CheckoutPath import encode_contents_path
from GithubAttempt import GithubAttempt, GithubOutcome, GithubStep, run_github_attempt
from GithubBudgetPolicy import GithubWork
from IncrementalCheckout import CheckoutCommit, RepositoryScope
from RecordJson import JsonValue, parse_json_value

pub struct RepoSyncHead do
  commit :: CheckoutCommit
  full_name :: String
  default_ref :: String
  tracked_ref :: String
  private :: Bool
end

pub type RepoSyncRead<T> do
  RepoSyncCurrent(T)
  RepoSyncRepositoryNotFound
  RepoSyncBranchUnavailable(Int)
  RepoSyncArchived
  RepoSyncDisabled
  RepoSyncAccessUncertain
end

# Send one GET to the fixed API origin with the matching repository grant,
# redirects disabled, a timeout, and the supplied response byte cap.
# Return HTTP statuses and headers intact for the attempt governor.
pub type RepoSyncGithubGet = Fun(RepositoryScope, String, Int) -> HttpResponse!String

struct RepositoryMetadata do
  full_name :: String
  default_ref :: String
  private :: Bool
  archived :: Bool
  disabled :: Bool
end

type RepoSyncState do
  StartRepoSyncRead
  AwaitRepository
  AwaitBranch(RepositoryMetadata)
end

fn valid_branch_ref(git_ref :: String) -> Bool do
  String.starts_with(git_ref, "refs/heads/")
    && git_ref != "refs/heads/"
    && Bytes.length(Bytes.from_utf8(git_ref)) <= 1024
    && !Regex.is_match(~r/[\x00-\x20\x7f~^:?*\[\\]|\.\.|@\{|\/\/|\/\.|\.lock(?:\/|\z)|[.\/]\z/,
      git_ref)
end

fn valid_full_name(name :: String) -> Bool do
  Regex.is_match(~r/\A[A-Za-z0-9-]{1,39}\/[A-Za-z0-9_.-]{1,100}\z/, name)
    && !String.ends_with(name, "/.")
    && !String.ends_with(name, "/..")
end

fn field(value :: JsonValue, key :: String) -> JsonValue!String do
  case value do
    JsonObject(members) ->
      case List.filter(members, fn member -> Tuple.first(member) == key end) do
        [(_, item)] -> Ok(item)
        _ -> Err("missing or duplicate GitHub repo sync field #{key}")
      end
    _ -> Err("invalid GitHub repo sync object")
  end
end

fn response_json(reply :: HttpResponse) -> JsonValue!String do
  let body = Result.map_err(Bytes.to_utf8(reply.body_bytes),
    fn _ -> "invalid GitHub repo sync UTF-8" end)?
  Result.map_err(parse_json_value(body), fn _ -> "invalid GitHub repo sync JSON" end)
end

fn repository_metadata(reply :: HttpResponse, repository_id :: Int) -> RepositoryMetadata!String do
  let value = response_json(reply)?
  case field(value, "id")? do
    JsonNumber(id) when id == "#{repository_id}" -> ()
    _ -> return Err("GitHub repo sync repository ID mismatch")
  end
  case (field(value, "full_name")?,
    field(value, "default_branch")?,
    field(value, "private")?,
    field(value, "archived")?,
    field(value, "disabled")?) do
    (JsonString(name), JsonString(branch), JsonBool(private), JsonBool(archived), JsonBool(disabled)) ->
      let default_ref = "refs/heads/#{branch}"
      if !valid_full_name(name) || !valid_branch_ref(default_ref) do
        return Err("invalid GitHub repo sync repository name or default branch")
      end
      Ok(RepositoryMetadata {
        full_name: name,
        default_ref: default_ref,
        private: private,
        archived: archived,
        disabled: disabled
      })
    _ -> Err("invalid GitHub repo sync repository metadata")
  end
end

fn branch_sha(reply :: HttpResponse, tracked_ref :: String) -> String!String do
  let value = response_json(reply)?
  case field(value, "ref")? do
    JsonString(git_ref) when git_ref == tracked_ref -> ()
    _ -> return Err("GitHub repo sync branch ref mismatch")
  end
  let object = field(value, "object")?
  case (field(object, "type")?, field(object, "sha")?) do
    (JsonString("commit"), JsonString(sha)) when Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha)
      && sha != "0000000000000000000000000000000000000000" -> Ok(sha)
    _ -> Err("invalid GitHub repo sync branch commit")
  end
end

fn request(get :: RepoSyncGithubGet,
  repository :: RepositoryScope,
  path :: String,
  limit :: Int) -> Fun() -> HttpResponse!String do
  fn -> case get(repository, path, limit) do
    Ok(reply) when Bytes.length(reply.body_bytes) <= limit -> Ok(reply)
    Ok(_) -> Err("GitHub repo sync response exceeds byte limit")
    Err(_) -> Err("GitHub repo sync transport failed")
  end end
end

fn read_step(repository :: RepositoryScope,
  tracked_ref :: String,
  get :: RepoSyncGithubGet,
  state :: RepoSyncState,
  response :: Option<HttpResponse>) -> GithubStep<RepoSyncState, RepoSyncRead<RepoSyncHead>>!String do
  let repo_path = "/repositories/#{repository.repository_id}"
  case (state, response) do
    (StartRepoSyncRead, None) ->
      Ok(GithubRequest(AwaitRepository, request(get, repository, repo_path, 262144)))
    (AwaitRepository, Some(reply)) when reply.status == 404 -> Ok(GithubDone(RepoSyncRepositoryNotFound))
    (AwaitRepository, Some(reply)) when reply.status == 200 ->
      let metadata = repository_metadata(reply, repository.repository_id)?
      if metadata.archived do
        return Ok(GithubDone(RepoSyncArchived))
      end
      if metadata.disabled do
        return Ok(GithubDone(RepoSyncDisabled))
      end
      let git_ref = String.slice(tracked_ref, 5, String.length(tracked_ref))
      let ref_path = "#{repo_path}/git/ref/#{encode_contents_path(git_ref)}"
      Ok(GithubRequest(AwaitBranch(metadata), request(get, repository, ref_path, 32768)))
    (AwaitBranch(_), Some(reply)) when reply.status == 404 || reply.status == 409 ->
      Ok(GithubDone(RepoSyncBranchUnavailable(reply.status)))
    (AwaitBranch(metadata), Some(reply)) when reply.status == 200 ->
      let sha = branch_sha(reply, tracked_ref)?
      Ok(GithubDone(RepoSyncCurrent(RepoSyncHead {
        commit: CheckoutCommit { repository: repository, sha: sha },
        full_name: metadata.full_name,
        default_ref: metadata.default_ref,
        tracked_ref: tracked_ref,
        private: metadata.private
      })))
    (_, Some(reply)) when reply.status == 401 -> Ok(GithubDone(RepoSyncAccessUncertain))
    (_, Some(reply)) -> Err("GitHub repo sync HTTP #{reply.status}")
    _ -> Err("missing GitHub repo sync response")
  end
end

# The caller supplies the authorized scope and tracked ref from durable state.
pub fn read_repo_sync_head(database_url :: String,
  attempt :: GithubAttempt,
  repository :: RepositoryScope,
  tracked_ref :: String,
  get :: RepoSyncGithubGet) -> GithubOutcome<RepoSyncRead<RepoSyncHead>>!String do
  let background = case attempt.work do
    Background -> true
    Interactive -> false
  end
  if !background
    || repository.installation_id <= 0
    || repository.repository_id <= 0
    || repository.installation_id != attempt.installation
    || !valid_branch_ref(tracked_ref) do
    return Err("invalid GitHub repo sync target")
  end
  # The pinned compiler needs closure-carried sum state at this generic boundary.
  run_github_attempt(database_url,
    attempt,
    fn -> StartRepoSyncRead end,
    fn state, response -> case read_step(repository, tracked_ref, get, state(), response)? do
      GithubDone(value) -> Ok(GithubDone(value))
      GithubRequest(next, thunk) -> Ok(GithubRequest(fn -> next end, thunk))
    end end)
end
