from LlmMetering import LlmFinalCall, LlmFinalStatus
from LlmReply import ReplyFailure
from RecordJson import JsonValue, parse_json_value

fn field(value :: JsonValue, name :: String) -> JsonValue!Unit do
  case value do
    JsonObject(entries) ->
      case List.filter(entries, fn((key, _)) -> key == name end) do
        [(_, item)] -> Ok(item)
        _ -> Err(())
      end
    _ -> Err(())
  end
end

fn text_field(value :: JsonValue, name :: String) -> String!Unit do
  case field(value, name) do
    Ok(JsonString(text)) -> Ok(text)
    _ -> Err(())
  end
end

fn tokens(object :: JsonValue, name :: String, limit :: Int) -> Int!Unit do
  case field(object, name) do
    Ok(JsonNumber(number)) ->
      case String.to_int(number) do
        Some(count) when count >= 0 && count <= limit -> Ok(count)
        _ -> Err(())
      end
    _ -> Err(())
  end
end

fn detail_tokens(usage :: JsonValue, details :: String, name :: String, limit :: Int) -> Int do
  case field(usage, details) do
    Ok(object) -> Result.unwrap_or(tokens(object, name, limit), 0)
    Err(_) -> 0
  end
end

fn decimal_exponent(text :: String) -> Int!Unit do
  if text == "" do
    Ok(0)
  else
    Option.ok_or(String.to_int(text), ())
  end
end

fn rounded_integer(digits :: String, places :: Int) -> Int!Unit do
  if places <= 0 do
    return Ok(1)
  end
  if places > 19 do
    return Err(())
  end
  let length = String.length(digits)
  if places >= length do
    return Option.ok_or(String.to_int(digits <> String.repeat("0", places - length)), ())
  end
  let whole = Option.ok_or(String.to_int(String.slice(digits, 0, places)), ())?
  if !Regex.is_match(~r/[1-9]/, String.slice(digits, places, length)) do
    return Ok(whole)
  end
  if whole == 9_223_372_036_854_775_807 do
    return Err(())
  end
  Ok(whole + 1)
end

fn usd_nanos(usage :: JsonValue) -> Int!Unit do
  let number = case field(usage, "cost") do
    Ok(JsonNumber(value)) -> value
    _ -> return Err(())
  end
  let parts = Option.ok_or(Regex.captures(~r/\A([0-9]+)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/, number), ())?
  let fraction = List.get(parts, 2)
  let digits = Regex.replace(~r/\A0+/, List.get(parts, 1) <> fraction, "")
  if digits == "" do
    return Ok(0)
  end
  let exponent = decimal_exponent(List.get(parts, 3))?
  if exponent > 300_000 do
    return Err(())
  end
  if exponent < -300_000 do
    return Ok(1)
  end
  rounded_integer(digits, String.length(digits) - String.length(fraction) + exponent + 9)
end

fn empty_call(status :: LlmFinalStatus, latency :: Int) -> LlmFinalCall do
  LlmFinalCall {
    status: status,
    cost_nusd: None,
    provider: None,
    http_status: None,
    prompt_tokens: 0,
    cached_tokens: 0,
    completion_tokens: 0,
    reasoning_tokens: 0,
    latency_ms: Some(latency),
    finish_reason: None
  }
end

pub fn failure_call(failure :: ReplyFailure, latency :: Int) -> LlmFinalCall do
  case failure do
    TimedOut -> empty_call(CallTimeout, latency)
    _ -> empty_call(CallProviderError, latency)
  end
end

fn trustworthy_usage(response :: HttpResponse, requested_model :: String) -> (JsonValue, String)!Unit do
  let body = Result.map_err(parse_json_value(response.body), fn _ -> () end)?
  let id = text_field(body, "id")?
  let provider = text_field(body, "provider")?
  if text_field(body, "model") != Ok(requested_model) || id == "" || provider == "" do
    return Err(())
  end
  let usage = field(body, "usage")?
  Ok((usage, provider))
end

fn with_usage(result :: LlmFinalCall, response :: HttpResponse, model :: String) -> LlmFinalCall!Unit do
  let (usage, provider) = trustworthy_usage(response, model)?
  let prompt = tokens(usage, "prompt_tokens", 2_147_483_647)?
  let completion = tokens(usage, "completion_tokens", 2_147_483_647)?
  let safe_provider = if Regex.is_match(~r/\A[a-zA-Z0-9_.\/:@-]{1,160}\z/, provider) do
    Some(provider)
  else
    None
  end
  let cost = case usd_nanos(usage) do
    Ok(nanos) -> Some(nanos)
    Err(_) -> None
  end
  Ok(%{result |
    cost_nusd: cost,
    provider: safe_provider,
    prompt_tokens: prompt,
    cached_tokens: detail_tokens(usage, "prompt_tokens_details", "cached_tokens", prompt),
    completion_tokens: completion,
    reasoning_tokens: detail_tokens(usage, "completion_tokens_details", "reasoning_tokens", completion)
  })
end

pub fn response_call_with_finish(response :: HttpResponse,
  model :: String,
  failure :: Option<ReplyFailure>,
  latency :: Int,
  completed_finish :: String) -> LlmFinalCall do
  let unknown = %{empty_call(CallProviderError, latency) | http_status: Some(response.status)}
  let (status, reason) = case failure do
    None -> (CallOk, completed_finish)
    Some(InvalidContent) -> (CallInvalidJson, completed_finish)
    Some(Truncated) -> (CallLength, "length")
    Some(HttpStatus(code)) -> return %{unknown | http_status: Some(code)}
    Some(ProviderInterrupted) -> return %{unknown | finish_reason: Some("error")}
    _ -> return unknown
  end
  let observed = %{unknown | finish_reason: Some(reason)}
  case with_usage(observed, response, model) do
    Ok(usage) when Option.is_some(usage.cost_nusd) -> %{usage | status: status}
    Ok(usage) -> usage
    Err(_) -> observed
  end
end

pub fn response_call(response :: HttpResponse,
  model :: String,
  failure :: Option<ReplyFailure>,
  latency :: Int) -> LlmFinalCall do
  response_call_with_finish(response, model, failure, latency, "stop")
end
