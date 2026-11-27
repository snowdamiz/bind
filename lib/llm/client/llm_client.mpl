from LlmReply import Completion, ReplyError, decode_reply, transport_error

pub type LlmTier do
  Fast
  Strong
end

pub struct LlmRoute do
  tier :: LlmTier
  model :: String
  endpoints :: List<String>
end

pub type PromptRole do
  SystemPrompt
  UserPrompt
  AssistantPrompt
end

pub struct PromptMessage do
  role :: PromptRole
  content :: String
end

struct WireMessage do
  role :: String
  content :: String
end deriving(Json)

pub struct CompletionInput do
  messages :: List<PromptMessage>
  session_id :: String
  schema_name :: String
  schema :: Json
end

pub type PreparationError do
  ProcessingDisabled
  EmptyAllowlist
  InvalidRoute
  InvalidInput
  ContextLimit
  GuardUnavailable
  GuardRejected
end deriving(Eq, Debug)

pub type LlmError do
  PreparationRejected(PreparationError)
  InvalidCredential
  CompletionFailed(ReplyError)
end

struct GuardedLlmRequest do
  model :: String
  body :: String
end

pub fn production_endpoint() -> String do
  "https://us.openrouter.ai/api/v1/chat/completions"
end

pub fn production_timeout_ms() -> Int do
  110_000
end

fn valid_model(route :: LlmRoute) -> Bool do
  case route.tier do
    Fast -> route.model == "deepseek/deepseek-v4.1-flash-1017"
    Strong -> List.contains([
        "anthropic/claude-opus-5.5",
        "anthropic/claude-sonnet-5.5",
        "openai/gpt-6.2-sol",
        "moonshotai/kimi-k3.1-pro"
      ],
      route.model)
  end
end

fn valid_endpoints(endpoints :: List<String>) -> Bool do
  let endpoint = ~r/\A[a-z0-9][a-z0-9-]*(\/[a-z0-9][a-z0-9._-]*)+\z/
  List.all(endpoints, fn slug -> Regex.is_match(endpoint, slug) end)
end

pub fn context_bytes(route :: LlmRoute) -> Int do
  # Section 10 estimates one token per three UTF-8 bytes.
  case route.tier do
    Fast -> 48_000
    Strong -> 96_000
  end
end

fn encode_message(message :: PromptMessage) -> WireMessage do
  let role = case message.role do
    SystemPrompt -> "system"
    UserPrompt -> "user"
    AssistantPrompt -> "assistant"
  end
  WireMessage { role: role, content: message.content }
end

fn closed_object_schema(schema :: Json) -> Bool do
  case (Json.object_get(schema, "type"), Json.object_get(schema, "additionalProperties")) do
    (Ok(kind), Ok(extra)) -> Json.as_string(kind) == Ok("object")
      && Json.as_bool(extra) == Ok(false)
    _ -> false
  end
end

pub fn valid_llm_session_id(session_id :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, session_id)
end

fn valid_input(input :: CompletionInput) -> Bool do
  let name = ~r/\A[A-Za-z0-9_-]{1,64}\z/
  List.length(input.messages) > 0
    && valid_llm_session_id(input.session_id)
    && Regex.is_match(name, input.schema_name)
    && closed_object_schema(input.schema)
end

pub fn validate_llm_route(route :: LlmRoute, processing_enabled :: Bool) -> Unit!PreparationError do
  if !processing_enabled do
    return Err(ProcessingDisabled)
  end
  if List.length(route.endpoints) == 0 do
    return Err(EmptyAllowlist)
  end
  if !valid_model(route) || !valid_endpoints(route.endpoints) do
    return Err(InvalidRoute)
  end
  Ok(())
end

pub fn llm_provider_parameters(route :: LlmRoute) -> Json do
  json {
    only: route.endpoints,
    zdr: true,
    data_collection: "deny",
    require_parameters: true,
    allow_fallbacks: false
  }
end

## Build the wire envelope. Only the transport may send a Stage 4 seal.
pub fn encode_request(route :: LlmRoute,
  input :: CompletionInput,
  processing_enabled :: Bool) -> String!PreparationError do
  validate_llm_route(route, processing_enabled)?
  if !valid_input(input) do
    return Err(InvalidInput)
  end
  let schema = Json.encode(json { name: input.schema_name, strict: true, schema: input.schema })
  let format = case Json.parse("""{"type":"json_schema","json_schema":#{schema}}""") do
    Ok(value) -> value
    Err(_) -> return Err(InvalidInput)
  end
  let body = Json.encode(json {
    model: route.model,
    messages: List.map(input.messages, encode_message),
    provider: llm_provider_parameters(route),
    response_format: format,
    session_id: input.session_id,
    max_tokens: 4_000,
    reasoning: json { effort: "low" },
    stream: false
  })
  if Bytes.length(Bytes.from_utf8(body)) > context_bytes(route) do
    return Err(ContextLimit)
  end
  Ok(body)
end

fn prepare_request(route :: LlmRoute,
  input :: CompletionInput,
  processing_enabled :: Bool,
  verify_final_body :: Fun(String) -> Unit!PreparationError) -> GuardedLlmRequest!PreparationError do
  let body = encode_request(route, input, processing_enabled)?
  verify_final_body(body)?
  Ok(GuardedLlmRequest { model: route.model, body: body })
end

fn send_completion<T>(prepared :: GuardedLlmRequest,
  api_key :: String,
  endpoint :: String,
  timeout_ms :: Int,
  decode_content :: Fun(Json) -> T!Unit) -> Completion<T>!LlmError do
  if String.length(api_key) > 1024 || !Regex.is_match(~r/\A[A-Za-z0-9._~+\/-]+=*\z/, api_key) do
    return Err(InvalidCredential)
  end
  let request = Http.build(:post, endpoint)
    |> Http.header("Authorization", "Bearer #{api_key}")
    |> Http.header("Accept", "application/json")
    |> Http.header("Content-Type", "application/json")
    |> Http.body(prepared.body)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(262_144)
    |> Http.timeout(timeout_ms)
    # Mesh defaults these two stages to 15 s and 30 s.
    |> Http.stage_timeout(:first_byte, timeout_ms)
    |> Http.stage_timeout(:body, timeout_ms)
  let started = Monotonic.now_nanos()
  let result = case Http.send(request) do
    Ok(response) ->
      let latency_ms = (Monotonic.now_nanos() - started) / 1_000_000
      decode_reply(response, prepared.model, latency_ms, decode_content)
    Err(error) -> Err(transport_error(error))
  end
  Result.map_err(result, fn error -> CompletionFailed(error) end)
end

pub fn complete<T>(route :: LlmRoute,
  input :: CompletionInput,
  processing_enabled :: Bool,
  api_key :: String,
  decode_content :: Fun(Json) -> T!Unit) -> Completion<T>!LlmError do
  # The metered transport owns production dispatch.
  let verified = prepare_request(route,
    input,
    processing_enabled,
    fn _body -> Err(GuardUnavailable) end)
  case verified do
    Ok(prepared) ->
      send_completion(prepared,
        api_key,
        production_endpoint(),
        production_timeout_ms(),
        decode_content)
    Err(error) -> Err(PreparationRejected(error))
  end
end
