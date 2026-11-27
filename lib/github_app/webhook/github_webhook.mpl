pub type TrackedBranch = Fun(Int, Int, String) -> Bool!String

pub type CountInvalidSignature = Fun() -> Unit

struct WebhookJob do
  worker :: String
  key :: String
  args :: Json
end

struct RepositoryPush do
  installation_id :: Int
  repository_id :: Int
  git_ref :: String
  head_sha :: String
end

type DeliveryWork do
  Ignore
  Push(RepositoryPush)
  Enqueue(WebhookJob)
end

fn valid_signature(secret :: borrow SecretBytes,
  body :: Bytes,
  signature :: Option<String>) -> Bool!CryptoError do
  let header = case signature do
    Some(value) when Regex.is_match(~r/\Asha256=[0-9a-fA-F]{64}\z/, value) -> value
    _ -> return Ok(false)
  end
  case Bytes.from_hex(String.slice(header, 7, 71)) do
    Ok(supplied) -> Ok(Bytes.secure_equals(Crypto.hmac_sha256_tag(secret, body)?, supplied))
    Err(_) -> Ok(false)
  end
end

fn field(value :: Json, name :: String) -> String!String do
  Json.as_string(Json.object_get(value, name)?)
end

fn positive_id(value :: Json, name :: String) -> Int!String do
  let id = Json.as_int(Json.object_get(value, name)?)?
  if id <= 0 do
    return Err("expected a positive GitHub identifier")
  end
  Ok(id)
end

fn object_id(payload :: Json, name :: String) -> Int!String do
  positive_id(Json.object_get(payload, name)?, "id")
end

fn parse_push(payload :: Json) -> DeliveryWork!String do
  let git_ref = field(payload, "ref")?
  if !String.starts_with(git_ref, "refs/heads/") do
    return Ok(Ignore)
  end
  let head_sha = field(payload, "after")?
  if git_ref == "refs/heads/" || !Regex.is_match(~r/\A[0-9a-f]{40}\z/, head_sha) do
    return Err("invalid push ref or SHA")
  end
  let installation_id = object_id(payload, "installation")?
  let repository_id = object_id(payload, "repository")?
  Ok(Push(RepositoryPush {
    installation_id: installation_id,
    repository_id: repository_id,
    git_ref: git_ref,
    head_sha: head_sha
  }))
end

fn edited_base(payload :: Json) -> String!String do
  let changes = Json.object_get(payload, "changes")?
  let base = Json.object_get(changes, "base")?
  field(Json.object_get(base, "ref")?, "from")
end

fn pull_request_job(payload :: Json) -> DeliveryWork!String do
  let action = field(payload, "action")?
  if action == "edited" do
    case edited_base(payload) do
      Ok(previous) when previous != "" -> ()
      _ -> return Ok(Ignore)
    end
  else if !List.contains(["opened", "synchronize", "reopened", "ready_for_review", "closed"],
    action) do
    return Ok(Ignore)
  end
  let installation_id = object_id(payload, "installation")?
  let repository_id = object_id(payload, "repository")?
  let number = positive_id(payload, "number")?
  Ok(Enqueue(WebhookJob {
    worker: "drift.analyze",
    key: "pull:#{repository_id}:#{number}",
    args: json { installation_id: installation_id, repository_id: repository_id, number: number }
  }))
end

fn release_job(payload :: Json) -> DeliveryWork!String do
  let installation_id = object_id(payload, "installation")?
  let repository_id = object_id(payload, "repository")?
  let deployment_id = object_id(payload, "deployment")?
  Ok(Enqueue(WebhookJob {
    worker: "release.record",
    key: "deployment:#{deployment_id}",
    args: json {
      installation_id: installation_id,
      repository_id: repository_id,
      deployment_id: deployment_id
    }
  }))
end

fn lifecycle_job(event_name :: String,
  payload :: Json,
  actions :: List<String>) -> DeliveryWork!String do
  let action = field(payload, "action")?
  if !List.contains(actions, action) do
    return Ok(Ignore)
  end
  let installation_id = object_id(payload, "installation")?
  let args = if event_name == "repository" do
    let repository_id = object_id(payload, "repository")?
    json {
      installation_id: installation_id,
      repository_id: repository_id,
      event: event_name,
      action: action
    }
  else
    json { installation_id: installation_id, event: event_name, action: action }
  end
  let key = if event_name == "installation" && action == "deleted" do
    "installation:#{installation_id}:deleted"
  else
    "installation:#{installation_id}"
  end
  Ok(Enqueue(WebhookJob {
    worker: "github.lifecycle",
    key: key,
    args: args
  }))
end

fn parse_work(event_name :: String, body :: Bytes) -> DeliveryWork!String do
  let payload = Json.parse(Bytes.to_utf8(body)?)?
  case event_name do
    "push" -> parse_push(payload)
    "pull_request" -> pull_request_job(payload)
    "deployment_status" -> release_job(payload)
    "installation" -> lifecycle_job(event_name,
      payload,
      ["created", "deleted", "suspend", "unsuspend"])
    "installation_repositories" -> lifecycle_job(event_name, payload, ["added", "removed"])
    "repository" -> lifecycle_job(event_name,
      payload,
      ["renamed", "transferred", "archived", "unarchived", "privatized", "publicized"])
    _ -> Ok(Ignore)
  end
end

fn resolve_job(work :: DeliveryWork, tracks_branch :: TrackedBranch) -> Option<WebhookJob>!String do
  case work do
    Ignore -> Ok(None)
    Enqueue(job) -> Ok(Some(job))
    Push(push) ->
      if !tracks_branch(push.installation_id, push.repository_id, push.git_ref)? do
        return Ok(None)
      end
      Ok(Some(WebhookJob {
        worker: "repo.sync",
        key: "repository:#{push.installation_id}:#{push.repository_id}",
        args: json {
          installation_id: push.installation_id,
          repository_id: push.repository_id,
          ref: push.git_ref,
          head_sha: push.head_sha
        }
      }))
  end
end

fn enqueue_delivery(conn :: borrow PgConn,
  delivery_id :: String,
  event_name :: String,
  job :: Option<WebhookJob>) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT set_config('lock_timeout', '1000ms', true), set_config('statement_timeout', '2500ms', true)",
    [])?
  let inserted = Pg.execute(conn,
    "INSERT INTO public.github_deliveries (delivery_id, event_name) VALUES ($1, $2) "
      <> "ON CONFLICT (delivery_id) DO NOTHING",
    [delivery_id, event_name])?
  case job do
    Some(work) when inserted == 1 ->
      # An executing job may already have read GitHub. Leave room for a successor.
      let spec = json {
        queue: "github",
        worker: work.worker,
        args: work.args,
        request_key: delivery_id,
        unique: json {
          key: work.key,
          states: ["available", "scheduled", "retryable"],
          period_ms: "infinity"
        }
      }
      let _ = Jobs.enqueue_in(conn, "bind-github", Json.encode(spec))?
      Ok(())
    _ -> Ok(())
  end
end

## Adopt the webhook secret in the request actor before calling this handler.
## tracks_branch reads a snapshot of trusted local project settings before the write transaction.
pub fn handle_github_webhook(request :: Request,
  pool :: PoolHandle,
  secret :: borrow SecretBytes,
  tracks_branch :: TrackedBranch,
  count_invalid_signature :: CountInvalidSignature) -> Response do
  let body = Request.body_bytes(request)
  case valid_signature(secret, body, Request.header(request, "X-Hub-Signature-256")) do
    Ok(true) -> ()
    Ok(false) ->
      count_invalid_signature()
      return HTTP.response(401, json { error: "invalid_signature" })
    Err(InvalidLength(_, _)) -> return HTTP.response(413, json { error: "payload_too_large" })
    Err(_) -> return HTTP.response(503, json { error: "webhook_unavailable" })
  end
  let delivery_id = case Request.header(request, "X-GitHub-Delivery") do
    Some(value) when Regex.is_match(~r/\A[A-Za-z0-9-]{1,128}\z/, value) -> value
    _ -> return HTTP.response(400, json { error: "invalid_delivery_id" })
  end
  let event_name = case Request.header(request, "X-GitHub-Event") do
    Some(value) when Regex.is_match(~r/\A[a-z0-9_]{1,64}\z/, value) -> value
    _ -> return HTTP.response(400, json { error: "invalid_event" })
  end
  let work = case parse_work(event_name, body) do
    Ok(parsed) -> parsed
    Err(_) -> return HTTP.response(400, json { error: "invalid_payload" })
  end
  let job = case resolve_job(work, tracks_branch) do
    Ok(resolved) -> resolved
    Err(_) -> return HTTP.response(503, json { error: "webhook_unavailable" })
  end
  case Repo.transaction(pool,
    fn(conn :: borrow PgConn) -> enqueue_delivery(conn, delivery_id, event_name, job) end) do
    Ok(_) -> HTTP.response(202, "")
    Err(_) -> HTTP.response(503, json { error: "webhook_unavailable" })
  end
end
