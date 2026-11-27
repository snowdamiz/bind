from ChatFixture import fixture_chat
from Guard import GuardBlock, GuardPolicy, GuardValue, PiiClass, ContextLimit, model_host
from LlmClient import LlmRoute, LlmTier, PreparationError, PromptRole, production_endpoint
from LlmMetering import LlmAttemptKey, LlmDenial
from LlmReply import ReplyFailure, RetryDisposition
from LlmTransport import CallBudget, ModelInput, ModelMessage, TransportError, complete_model
from RecordJson import JsonValue, parse_json_value

fn route(mode :: String) -> LlmRoute do
  LlmRoute {
    tier: Fast,
    model: "deepseek/deepseek-v4.1-flash-1017",
    endpoints: if mode == "empty" do [] else ["wafer/us"] end
  }
end

fn policy(mode :: String) -> GuardPolicy do
  GuardPolicy {
    model_processing: mode != "opt-out",
    target_host: if mode == "wrong-host" do "fixture.test" else model_host() end,
    context: Enrich,
    time_budget_ms: if mode == "deadline" do 0 else 5_000 end,
    extra_vendor_prefixes: if mode == "rule-error" do ["invalid prefix"] else ["fixture-provider-"] end
  }
end

fn seeded_prompt(path :: String) -> GuardValue!String do
  case parse_json_value(File.read(path)?)? do
    JsonArray(items) ->
      let texts = for item in items do
        case item do
          JsonString(text) -> TextValue(text)
          _ -> return Err("seeded input must be text")
        end
      end
      Ok(JsonText(ObjectValue([
        ("corpus", ArrayValue(texts)),
        ("name", Classified(Name, TextValue("Fixture Name"))),
        ("sample_uuid", TextValue("f543c154-b273-4f08-ab08-ea35a84f8d37")),
        ("duration_ns", IntValue(123456789)),
        ("code", CodeSnippet("src/fixture.ts", "logger.info(\"fixture@example.test\")"))
      ])))
    _ -> Err("expected corpus array")
  end
end

fn message(mode :: String, corpus :: String) -> GuardValue!String do
  case mode do
    "masked" -> seeded_prompt(corpus)
    "denied-path" -> Ok(CodeSnippet("src/.ENV.local", "fixture private source"))
    "residual" -> Ok(TextValue("Authorization: \"fixture residual\""))
    "detector-failed" -> Ok(TextValue("fixture detector error"))
    "detector-panic" -> Ok(TextValue("fixture detector panic"))
    "oversized" -> Ok(TextValue(String.repeat("x", 48_001)))
    "unsafe-schema" -> Ok(TextValue("schema guard fixture"))
    _ -> Ok(TextValue(mode))
  end
end

fn input(mode :: String, corpus :: String) -> ModelInput!String do
  let description = if mode == "unsafe-schema" do "name@example.test" else "fixture label" end
  let schema = Json.parse("""{"type":"object","properties":{"label":{"type":"string","description":"#{description}"}},"required":["label"],"additionalProperties":false}""")?
  let content = message(mode, corpus)?
  Ok(ModelInput {
    messages: [ModelMessage { role: SystemPrompt, content: TextValue("Return a fixture label.") },
      ModelMessage { role: UserPrompt, content: content }],
    session_id: "f543c154-b273-4f08-ab08-ea35a84f8d37",
    schema_name: "synthetic",
    schema: schema
  })
end

fn decode_label(value :: Json) -> String!Unit do
  case Json.object_get(value, "label") do
    Ok(field) -> Result.map_err(Json.as_string(field), fn _ -> () end)
    Err(_) -> Err(())
  end
end

fn error_name(error :: TransportError) -> String do
  case error do
    WirePreparationFailed(PreparationError.EmptyAllowlist) -> "empty"
    GuardBlocked(ProjectOptedOut) -> "opt-out"
    GuardBlocked(InvalidTarget) -> "wrong-host"
    GuardBlocked(GuardTimedOut) -> "deadline"
    GuardBlocked(ContextExceeded) -> "oversized"
    GuardBlocked(DeniedSourcePath) -> "denied-path"
    GuardBlocked(ResidualSecret(_)) -> "residual"
    GuardBlocked(DetectorFailed) -> "detector-failed"
    GuardBlocked(GuardBlock.InvalidRequest) -> "guard-invalid"
    MeteringDenied(ProjectBudget) -> "project-denied"
    MeteringDenied(ProjectProcessingDisabled) -> "project-processing-disabled"
    MeteringDenied(BreakerOpen) -> "breaker-open"
    MeteringDenied(MeterUnconfigured) -> "unconfigured"
    DuplicateAttempt -> "duplicate"
    CredentialUnavailable -> "credential-unavailable"
    ProviderFailed(reply) ->
      case (reply.failure, reply.retry) do
        (HttpStatus(403), OpenConfigurationBreaker) -> "routing"
        (HttpStatus(402), OpenBackgroundCreditBreaker) -> "credits"
        (HttpStatus(429), RetryAfterSeconds(12)) -> "rate-limited"
        (Truncated, ReviseRequest) -> "length"
        (InvalidContent, DoNotRetry) -> "invalid-json"
        (UnexpectedToolCall, DoNotRetry) -> "unexpected-tool"
        (TimedOut, Backoff) -> "timeout"
        (InvalidResponse, _) -> "invalid-provider-response"
        (TransportFailed, _) -> "provider-transport-failed"
        (HttpStatus(status), _) -> "provider HTTP #{status}"
        _ -> "unexpected provider result"
      end
    _ -> "unexpected transport result"
  end
end

fn run(mode :: String, run_id :: String, corpus :: String, project_id :: Int) -> String!String do
  let pool = Pool.open(Env.get("BIND_LLM_TEST_DATABASE_URL", ""), 1, 1, 10_000)?
  if String.starts_with(mode, "chat-") do
    let result = fixture_chat(pool, route(mode), policy(mode), mode, run_id, project_id)
    Pool.close(pool)
    return result
  end
  let request = input(mode, corpus)?
  let budget = CallBudget {
    key: LlmAttemptKey { project_id: project_id, run_id: run_id, turn: 0 },
    purpose: "structure.enrich",
    shapes: 1,
    reserved_nusd: 100
  }
  let result = complete_model(pool, route(mode), policy(mode), request, budget, decode_label)
  Pool.close(pool)
  case result do
    Ok(reply) -> Ok("ok " <> reply.content)
    Err(error) -> Ok(error_name(error))
  end
end

fn main() do
  if !String.starts_with(production_endpoint(), "http://127.0.0.1:") do
    panic("transport gate requires synthetic loopback")
  end
  let args = Env.args()
  let project_id = case String.to_int(List.get(args, 4)) do
    Some(id) -> id
    None -> panic("transport fixture requires a project ID")
  end
  case run(List.get(args, 1), List.get(args, 2), List.get(args, 3), project_id) do
    Ok(result) -> println(result)
    Err(_) -> panic("transport fixture setup failed")
  end
end
