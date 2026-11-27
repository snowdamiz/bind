from LlmClient import (
  LlmRoute,
  PromptMessage,
  CompletionInput,
  LlmError,
  PreparationError,
  complete,
  fixture_preflight,
  fixture_production_limits,
  fixture_complete
)
from LlmReply import ReplyFailure, RetryDisposition

fn fast_route() -> LlmRoute do
  LlmRoute {
    tier: Fast,
    model: "deepseek/deepseek-v4.1-flash-1017",
    endpoints: ["wafer/us", "morph/fp8", "inference-net/us", "particle-ai/us"]
  }
end

fn strong_route() -> LlmRoute do
  LlmRoute {
    tier: Strong,
    model: "anthropic/claude-sonnet-5.5",
    endpoints: ["amazon-bedrock/test-us"]
  }
end

fn fixture_input(scenario :: String) -> CompletionInput do
  let schema = case Json.parse("""
    {"type":"object","properties":{"label":{"type":"string"}},"required":["label"],"additionalProperties":false}
  """) do
    Ok(value) -> value
    Err(_) -> panic("invalid fixture schema")
  end
  CompletionInput {
    messages: [
      PromptMessage { role: SystemPrompt, content: "Return a synthetic \"label\"." },
      PromptMessage { role: UserPrompt, content: scenario }
    ],
    session_id: "f543c154-b273-4f08-ab08-ea35a84f8d37",
    schema_name: "synthetic",
    schema: schema
  }
end

fn decode_label(content :: Json) -> String!Unit do
  case Json.object_get(content, "label") do
    Ok(value) ->
      case Json.as_string(value) do
        Ok(label) when Json.encode(content) == Json.encode(json { label: label })
        _ -> Err(())
      end
    Err(_) -> Err(())
  end
end

fn expect_rejected(result :: String!PreparationError, reason :: PreparationError) do
  case result do
    Err(error) -> assert_eq(error, reason)
    Ok(_) -> panic("preparation unexpectedly accepted")
  end
end

test("production endpoint and timeout are fixed and guard preparation fails closed") do
  assert_eq(fixture_production_limits(),
    ("https://us.openrouter.ai/api/v1/chat/completions", 110_000))
  let input = fixture_input("synthetic request")
  let route = fast_route()
  let must_not_scan = fn _ -> panic("invalid request reached the guard") end
  expect_rejected(fixture_preflight(%{route | endpoints: []}, input, true, must_not_scan),
    EmptyAllowlist)
  expect_rejected(fixture_preflight(%{route | endpoints: ["wafer"]}, input, true, must_not_scan),
    InvalidRoute)
  expect_rejected(fixture_preflight(%{route | endpoints: ["wafer/*"]}, input, true, must_not_scan),
    InvalidRoute)
  expect_rejected(fixture_preflight(%{route | model: "google/gemini-4-carbon"},
      input,
      true,
      must_not_scan),
    InvalidRoute)
  expect_rejected(fixture_preflight(route, input, false, must_not_scan), ProcessingDisabled)
  expect_rejected(fixture_preflight(route, input, true, fn _ -> Err(GuardRejected) end),
    GuardRejected)
  # An empty key would win if preparation were bypassed by the normal entry point.
  case complete(route, input, true, "", decode_label) do
    Err(PreparationRejected(GuardUnavailable)) -> ()
    _ -> panic("production preparation accepted without its guard")
  end
  case complete(%{route | endpoints: []}, input, true, "", decode_label) do
    Err(PreparationRejected(EmptyAllowlist)) -> ()
    _ -> panic("production preparation accepted an empty allowlist")
  end
end

fn require_body(result :: String!PreparationError) -> String do
  case result do
    Ok(body) -> body
    Err(_) -> panic("valid fixture preparation rejected")
  end
end

fn assert_context_limit(route :: LlmRoute, limit :: Int) do
  let allow = fn _ -> Ok(()) end
  let empty = require_body(fixture_preflight(route, fixture_input(""), true, allow))
  let overhead = Bytes.length(Bytes.from_utf8(empty))
  let marker = "界"
  let repeats = (limit - overhead) / 3
  let pad = String.repeat("a", limit - overhead - 3 * repeats)
  let at_limit = String.repeat(marker, repeats) <> pad
  let body = require_body(fixture_preflight(route, fixture_input(at_limit), true, allow))
  assert_eq(Bytes.length(Bytes.from_utf8(body)), limit)
  let too_large = fixture_input(at_limit <> "a")
  expect_rejected(fixture_preflight(route,
      too_large,
      true,
      fn _ -> panic("oversize reached the guard") end),
    ContextLimit)
end

test("serialized UTF-8 byte budget is checked before the final guard for both tiers") do
  assert_context_limit(fast_route(), 48_000)
  assert_context_limit(strong_route(), 96_000)
end

fn expect_failure(result, failure :: ReplyFailure, retry :: RetryDisposition) do
  case result do
    Err(CompletionFailed(error)) ->
      assert_eq(error.failure, failure)
      assert_eq(error.retry, retry)
    _ -> panic("expected a typed completion failure")
  end
end

test("loopback checks structured output, refusal, truncation, timeout and retry dispositions") do
  let port = case String.to_int(Env.get("BIND_LLM_FIXTURE_PORT", "")) do
    Some(value) -> value
    None -> panic("run tests/verify_loopback.py to start the loopback fixture")
  end
  let key = Env.get("BIND_LLM_FIXTURE_KEY", "")
  let route = fast_route()
  let attempt = fn scenario -> fixture_complete(port,
    route,
    fixture_input(scenario),
    key,
    2_000,
    decode_label) end
  case fixture_complete(port,
    route,
    fixture_input("invalid-key"),
    "bad\nkey",
    2_000,
    decode_label) do
    Err(InvalidCredential) -> ()
    _ -> panic("invalid credential was accepted")
  end
  case attempt("valid") do
    Ok(reply) ->
      assert_eq(reply.content, "synthetic label")
      assert_eq(reply.id, "fixture-1")
      assert_eq(reply.model, route.model)
      assert_eq(reply.provider, "Fixture US")
      assert_eq(Json.object_get(reply.usage, "prompt_tokens"), Json.parse("18"))
      assert(reply.latency_ms >= 0)
    Err(_) -> panic("expected a schema-valid completion")
  end
  let strong = strong_route()
  case fixture_complete(port, strong, fixture_input("strong"), key, 2_000, decode_label) do
    Ok(reply) -> assert_eq(reply.model, strong.model)
    Err(_) -> panic("strong route failed")
  end
  expect_failure(attempt("schema-mismatch"), InvalidContent, DoNotRetry)
  expect_failure(attempt("bad-json"), InvalidContent, DoNotRetry)
  expect_failure(attempt("wrong-model"), InvalidResponse, DoNotRetry)
  expect_failure(attempt("refusal"), Refused, DoNotRetry)
  expect_failure(attempt("filtered"), Refused, DoNotRetry)
  expect_failure(attempt("truncated-empty"), Truncated, ReviseRequest)
  expect_failure(attempt("truncated-partial"), Truncated, ReviseRequest)
  expect_failure(attempt("tools"), UnexpectedToolCall, DoNotRetry)
  expect_failure(attempt("interrupted"), ProviderInterrupted, RetryOnce)
  expect_failure(attempt("rate-limited"), HttpStatus(429), RetryAfterSeconds(12))
  expect_failure(attempt("credit"), HttpStatus(402), OpenBackgroundCreditBreaker)
  expect_failure(attempt("region"), HttpStatus(403), OpenConfigurationBreaker)
  expect_failure(attempt("no-intersection"), HttpStatus(404), OpenConfigurationBreaker)
  expect_failure(attempt("unavailable"), HttpStatus(503), Backoff)
  expect_failure(attempt("retry-date"), HttpStatus(502), RetryAfterSeconds(0))
  expect_failure(attempt("redirect"), HttpStatus(307), DoNotRetry)
  expect_failure(attempt("oversized-response"), ResponseTooLarge, DoNotRetry)
  expect_failure(fixture_complete(port, route, fixture_input("timeout"), key, 100, decode_label),
    TimedOut,
    Backoff)
end
