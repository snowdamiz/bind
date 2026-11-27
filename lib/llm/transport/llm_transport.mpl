import LlmClient
import LlmMetering
from Guard import GuardBlock, GuardPolicy, GuardValue, request_body
from LlmClient import (
  CompletionInput,
  LlmRoute,
  PreparationError,
  PromptMessage,
  PromptRole,
  context_bytes,
  encode_request,
  production_endpoint,
  production_timeout_ms
)
from LlmMetering import (
  LlmAdmission,
  LlmAttempt,
  LlmAttemptKey,
  LlmDenial,
  LlmPermit,
  LlmSettlement,
  can_dispatch,
  finalize,
  record_guard_blocked,
  reserve
)
from LlmReply import Completion, ReplyError, ReplyFailure, RetryDisposition, decode_reply, decode_reply_text, transport_error
from LlmTransport.Request import seal_completion
from LlmTransport.Usage import failure_call, response_call

pub struct ModelMessage do
  role :: PromptRole
  content :: GuardValue
end

pub struct ModelInput do
  messages :: List<ModelMessage>
  # Server-generated UUID v4 for provider routing.
  session_id :: String
  schema_name :: String
  schema :: Json
end

pub struct CallBudget do
  key :: LlmAttemptKey
  purpose :: String
  shapes :: Int
  reserved_nusd :: Int
end

pub type TransportError do
  WirePreparationFailed(PreparationError)
  GuardBlocked(GuardBlock)
  MeteringUnavailable
  MeteringDenied(LlmDenial)
  DuplicateAttempt
  DispatchExpired
  CredentialUnavailable
  SettlementFailed
  ProviderFailed(ReplyError)
end

fn metered_attempt(route :: LlmRoute, budget :: CallBudget) -> LlmAttempt do
  let tier = case route.tier do
    LlmClient.Fast -> LlmMetering.Fast
    LlmClient.Strong -> LlmMetering.Strong
  end
  LlmAttempt {
    key: budget.key,
    purpose: budget.purpose,
    tier: tier,
    model: route.model,
    shapes: budget.shapes
  }
end

fn record_block(pool :: PoolHandle, attempt :: LlmAttempt) -> Unit!TransportError do
  Result.map_err(record_guard_blocked(pool, attempt), fn _ -> MeteringUnavailable end)
end

fn admit(pool :: PoolHandle, attempt :: LlmAttempt, reserved_nusd :: Int) -> LlmPermit!TransportError do
  case reserve(pool, attempt, reserved_nusd) do
    Ok(Admitted(permit)) -> Ok(permit)
    Ok(DispatchWindowElapsed) -> Err(DispatchExpired)
    Ok(AlreadyRecorded) -> Err(DuplicateAttempt)
    Ok(Denied(reason)) -> Err(MeteringDenied(reason))
    Err(_) -> Err(MeteringUnavailable)
  end
end

fn credential() -> String!TransportError do
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if !String.starts_with(directory, "/") do
    return Err(CredentialUnavailable)
  end
  let raw = Result.map_err(File.read_bytes(directory <> "/openrouter_api_key", 0, 1_027),
    fn _ -> CredentialUnavailable end)?
  let text = Result.map_err(Bytes.to_utf8(raw), fn _ -> CredentialUnavailable end)?
  let key = Regex.replace(~r/\r?\n\z/, text, "")
  if String.length(key) > 1_024 || !Regex.is_match(~r/\A[A-Za-z0-9._~+\/-]+=*\z/, key) do
    return Err(CredentialUnavailable)
  end
  Ok(key)
end

fn complete<T>(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ModelInput,
  budget :: CallBudget,
  decode :: Fun(HttpResponse, String, Int) -> Completion<T>!ReplyError) -> Completion<T>!TransportError do
  let attempt = metered_attempt(route, budget)
  let layout = CompletionInput {
    messages: List.map(input.messages, fn message -> PromptMessage { role: message.role, content: "" } end),
    session_id: input.session_id,
    schema_name: input.schema_name,
    schema: input.schema
  }
  let template = case encode_request(route, layout, policy.model_processing) do
    Ok(body) -> body
    Err(ProcessingDisabled) ->
      record_block(pool, attempt)?
      return Err(GuardBlocked(GuardBlock.ProjectOptedOut))
    Err(EmptyAllowlist) ->
      record_block(pool, attempt)?
      return Err(WirePreparationFailed(PreparationError.EmptyAllowlist))
    Err(ContextLimit) ->
      record_block(pool, attempt)?
      return Err(GuardBlocked(GuardBlock.ContextExceeded))
    Err(error) -> return Err(WirePreparationFailed(error))
  end
  let sealed = case seal_completion(policy, template, List.map(input.messages, fn message -> message.content end)) do
    Ok(body) -> body
    Err(block) ->
      record_block(pool, attempt)?
      return Err(GuardBlocked(block))
  end
  let body = request_body(sealed)
  if Bytes.length(Bytes.from_utf8(body)) > context_bytes(route) do
    record_block(pool, attempt)?
    return Err(GuardBlocked(GuardBlock.ContextExceeded))
  end
  let key = credential()?
  let permit = admit(pool, attempt, budget.reserved_nusd)?
  let timeout = production_timeout_ms()
  let request = Http.build(:post, production_endpoint())
    |> Http.header("Authorization", "Bearer #{key}")
    |> Http.header("Accept", "application/json")
    |> Http.header("Content-Type", "application/json")
    |> Http.body(body)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(262_144)
    |> Http.timeout(timeout)
    |> Http.stage_timeout(:first_byte, timeout)
    |> Http.stage_timeout(:body, timeout)
  let started = Monotonic.now_nanos()
  if !can_dispatch(permit) do
    let _ = Http.cancel(request)
    return Err(DispatchExpired)
  end
  let (result, settlement) = case Http.send(request) do
    Ok(response) ->
      let latency = (Monotonic.now_nanos() - started) / 1_000_000
      let decoded = decode(response, route.model, latency)
      let failure = case decoded do
        Ok(_) -> None
        Err(error) -> Some(error.failure)
      end
      (decoded, response_call(response, route.model, failure, latency))
    Err(error) ->
      let latency = (Monotonic.now_nanos() - started) / 1_000_000
      let reply = transport_error(error)
      (Err(reply), failure_call(reply.failure, latency))
  end
  case finalize(pool, budget.key, settlement) do
    Ok(Finalized) | Ok(SameFinalization) -> Result.map_err(result, fn error -> ProviderFailed(error) end)
    _ -> Err(SettlementFailed)
  end
end

## Reserve the worst-case charge across all allowed endpoints. Each provider attempt uses a new turn.
pub fn complete_model<T>(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ModelInput,
  budget :: CallBudget,
  decode_content :: Fun(Json) -> T!Unit) -> Completion<T>!TransportError do
  complete(pool, route, policy, input, budget,
    fn(response, model, latency) -> decode_reply(response, model, latency, decode_content) end)
end

## Apply the same guard and meter with a decoder that needs the original content string.
pub fn complete_model_text<T>(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ModelInput,
  budget :: CallBudget,
  decode_content :: Fun(String) -> T!Unit) -> Completion<T>!TransportError do
  complete(pool, route, policy, input, budget, fn(response, model, latency) do
    let raw = decode_reply_text(response, model, latency)?
    let content = Result.map_err(decode_content(raw.content),
      fn _ -> ReplyError { failure: InvalidContent, retry: DoNotRetry } end)?
    Ok(Completion { content: content, id: raw.id, model: raw.model, provider: raw.provider,
      usage: raw.usage, latency_ms: raw.latency_ms })
  end)
end
