import LlmClient
import LlmMetering
from Guard import GuardBlock, GuardPolicy, GuardValue, GuardedInput, request_body
from LlmClient import (
  CompletionInput,
  LlmRoute,
  PreparationError,
  PromptMessage,
  PromptRole,
  context_bytes,
  encode_request,
  production_endpoint,
  production_timeout_ms,
  validate_llm_route
)
from LlmMetering import (
  LlmAdmission,
  LlmAttempt,
  LlmAttemptKey,
  LlmDenial,
  LlmFinalCall,
  LlmPermit,
  LlmSettlement,
  can_dispatch,
  finalize,
  record_guard_blocked,
  reserve
)
from LlmReply import Completion, ReplyError, ReplyFailure, RetryDisposition, decode_reply, decode_reply_text, transport_error
from LlmTransport.Chat import ChatModelCompletion, ChatModelInput, chat_finish_reason, decode_chat_reply
from LlmTransport.ChatRequest import seal_chat
from LlmTransport.ChatStream import normalize_chat_body
from LlmTransport.Request import seal_completion
from LlmTransport.Usage import failure_call, response_call, response_call_with_finish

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

fn preparation_error(error :: PreparationError) -> TransportError do
  case error do
    ProcessingDisabled -> GuardBlocked(GuardBlock.ProjectOptedOut)
    ContextLimit -> GuardBlocked(GuardBlock.ContextExceeded)
    _ -> WirePreparationFailed(error)
  end
end

fn prepare_model(route :: LlmRoute, policy :: GuardPolicy, input :: ModelInput) -> GuardedInput!TransportError do
  let layout = CompletionInput {
    messages: List.map(input.messages, fn message -> PromptMessage { role: message.role, content: "" } end),
    session_id: input.session_id,
    schema_name: input.schema_name,
    schema: input.schema
  }
  let template = Result.map_err(encode_request(route, layout, policy.model_processing), preparation_error)?
  let contents = List.map(input.messages, fn message -> message.content end)
  let sealed = Result.map_err(seal_completion(policy, template, contents), fn block -> GuardBlocked(block) end)?
  if Bytes.length(Bytes.from_utf8(request_body(sealed))) > context_bytes(route) do
    return Err(GuardBlocked(GuardBlock.ContextExceeded))
  end
  Ok(sealed)
end

fn reply_failure<T>(result :: T!ReplyError) -> Option<ReplyFailure> do
  case result do
    Ok(_) -> None
    Err(error) -> Some(error.failure)
  end
end

fn dispatch<T>(pool :: PoolHandle,
  route :: LlmRoute,
  budget :: CallBudget,
  prepared :: GuardedInput!TransportError,
  timeout :: Int,
  deadline_ns :: Option<Int>,
  accept :: String,
  observe :: Fun(HttpResponse, String, Int) -> (T!ReplyError, LlmFinalCall)) -> (T, GuardedInput)!TransportError do
  let attempt = metered_attempt(route, budget)
  let sealed = case prepared do
    Ok(value) -> value
    Err(GuardBlocked(_) as error) | Err(WirePreparationFailed(PreparationError.EmptyAllowlist) as error) ->
      record_block(pool, attempt)?
      return Err(error)
    Err(error) -> return Err(error)
  end
  if deadline_ns_expired(deadline_ns) do return Err(DispatchExpired) end
  let key = credential()?
  # Postgres checks project processing here even when the caller's guard policy allowed it.
  let permit = admit(pool, attempt, budget.reserved_nusd)?
  let request = Http.build(:post, production_endpoint())
    |> Http.header("Authorization", "Bearer #{key}")
    |> Http.header("Accept", accept)
    |> Http.header("Content-Type", "application/json")
    |> Http.body(request_body(sealed))
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(262_144)
  let remaining = case deadline_ns do
    Some(deadline) -> Math.min(timeout, (deadline - Monotonic.now_nanos()) / 1_000_000)
    None -> timeout
  end
  if remaining <= 0 do
    let _ = Http.cancel(request)
    return Err(DispatchExpired)
  end
  let request = request
    |> Http.timeout(remaining)
    |> Http.stage_timeout(:first_byte, remaining)
    |> Http.stage_timeout(:body, remaining)
  let started = Monotonic.now_nanos()
  if !can_dispatch(permit) || deadline_ns_expired(deadline_ns) do
    let _ = Http.cancel(request)
    return Err(DispatchExpired)
  end
  let (result, settlement) = case Http.send(request) do
    Ok(response) -> observe(response, route.model, (Monotonic.now_nanos() - started) / 1_000_000)
    Err(error) ->
      let latency = (Monotonic.now_nanos() - started) / 1_000_000
      let reply = transport_error(error)
      (Err(reply), failure_call(reply.failure, latency))
  end
  case finalize(pool, budget.key, settlement) do
    Ok(Finalized) | Ok(SameFinalization) ->
      if deadline_ns_expired(deadline_ns) do return Err(DispatchExpired) end
      let reply = Result.map_err(result, fn error -> ProviderFailed(error) end)?
      Ok((reply, sealed))
    _ -> Err(SettlementFailed)
  end
end

fn deadline_ns_expired(deadline_ns :: Option<Int>) -> Bool do
  Option.unwrap_or(Option.map(deadline_ns, fn deadline -> Monotonic.now_nanos() >= deadline end), false)
end

fn complete<T>(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ModelInput,
  budget :: CallBudget,
  decode :: Fun(HttpResponse, String, Int) -> Completion<T>!ReplyError) -> Completion<T>!TransportError do
  let (completion, _) = dispatch(pool, route, budget, prepare_model(route, policy, input), production_timeout_ms(),
    None, "application/json",
    fn(response, model, latency) do
      let decoded = decode(response, model, latency)
      let observed = (decoded, response_call(response, model, reply_failure(decoded), latency))
      observed
    end)?
  Ok(completion)
end

fn prepare_chat(route :: LlmRoute, policy :: GuardPolicy, input :: ChatModelInput) -> GuardedInput!TransportError do
  Result.map_err(validate_llm_route(route, policy.model_processing), preparation_error)?
  Result.map_err(seal_chat(route, policy, input), fn block -> GuardBlocked(block) end)
end

fn chat_timeout_ms() -> Int = 60_000

fn complete_chat_dispatch(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ChatModelInput,
  key :: LlmAttemptKey,
  reserved_nusd :: Int,
  deadline_ns :: Option<Int>) -> (ChatModelCompletion, GuardedInput)!TransportError do
  let budget = CallBudget { key: key, purpose: "chat.answer", shapes: 0, reserved_nusd: reserved_nusd }
  if deadline_ns_expired(deadline_ns) do return Err(DispatchExpired) end
  dispatch(pool, route, budget, prepare_chat(route, policy, input), chat_timeout_ms(),
    deadline_ns, "text/event-stream, application/json",
    fn(response, model, latency) do
      case normalize_chat_body(response) do
        Ok(body) ->
          let normalized = %{response | body: body, body_bytes: Bytes.from_utf8(body)}
          let decoded = decode_chat_reply(normalized, model, latency, input.tools)
          let settlement = response_call_with_finish(normalized, model, reply_failure(decoded), latency,
            chat_finish_reason(normalized))
          let observed = (decoded, settlement)
          observed
        Err(error) -> (Err(error), response_call(response, model, Some(error.failure), latency))
      end
    end)
end

## Reserve a chat attempt and return a complete checked reply.
pub fn complete_chat(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ChatModelInput,
  key :: LlmAttemptKey,
  reserved_nusd :: Int) -> ChatModelCompletion!TransportError do
  let (completion, _) = complete_chat_dispatch(pool, route, policy, input, key, reserved_nusd, None)?
  Ok(completion)
end

## Return the exact guarded request used by this reply so callers can bind its evidence.
pub fn complete_chat_before(pool :: PoolHandle,
  route :: LlmRoute,
  policy :: GuardPolicy,
  input :: ChatModelInput,
  key :: LlmAttemptKey,
  reserved_nusd :: Int,
  deadline_ns :: Int) -> (ChatModelCompletion, GuardedInput)!TransportError do
  complete_chat_dispatch(pool, route, policy, input, key, reserved_nusd, Some(deadline_ns))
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
