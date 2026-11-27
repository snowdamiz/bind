pub type ReplyFailure do
  HttpStatus(Int)
  TimedOut
  TransportFailed
  ResponseTooLarge
  InvalidResponse
  InvalidContent
  ProviderInterrupted
  Refused
  Truncated
  UnexpectedToolCall
end deriving(Eq, Debug)

pub type RetryDisposition do
  DoNotRetry
  Backoff
  RetryAfterSeconds(Int)
  RetryOnce
  ReviseRequest
  OpenConfigurationBreaker
  OpenBackgroundCreditBreaker
end deriving(Eq, Debug)

pub struct ReplyError do
  failure :: ReplyFailure
  retry :: RetryDisposition
end

pub struct Completion<T> do
  content :: T
  id :: String
  model :: String
  provider :: String
  usage :: Json
  latency_ms :: Int
end

fn reply_error(failure :: ReplyFailure, retry :: RetryDisposition) -> ReplyError do
  ReplyError { failure: failure, retry: retry }
end

fn invalid_response() -> ReplyError do
  reply_error(InvalidResponse, DoNotRetry)
end

fn http_date(value :: String) -> Option<DateTime> do
  let pattern = ~r/\A(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), ([0-9]{2}) ([A-Z][a-z]{2}) ([0-9]{4}) ([0-9]{2}:[0-9]{2}:[0-9]{2}) GMT\z/
  case Regex.captures(pattern, value) do
    None
    Some(parts) ->
      let day = List.get(parts, 1)
      let months = %{
        "Jan" => "01",
        "Feb" => "02",
        "Mar" => "03",
        "Apr" => "04",
        "May" => "05",
        "Jun" => "06",
        "Jul" => "07",
        "Aug" => "08",
        "Sep" => "09",
        "Oct" => "10",
        "Nov" => "11",
        "Dec" => "12"
      }
      let month_name = List.get(parts, 2)
      if !Map.has_key(months, month_name) do
        return None
      end
      let month = Map.get(months, month_name)
      let year = List.get(parts, 3)
      let time = List.get(parts, 4)
      case DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z") do
        Ok(date) -> Some(date)
        Err(_) -> None
      end
  end
end

fn rate_limit_retry(headers :: Map<String, String>) -> RetryDisposition do
  if !Map.has_key(headers, "retry-after") do
    return Backoff
  end
  let value = String.trim(Map.get(headers, "retry-after"))
  if Regex.is_match(~r/\A[0-9]+\z/, value) do
    # An unrepresentable delay should never fall through to a short backoff.
    case String.to_int(value) do
      Some(seconds) -> return RetryAfterSeconds(seconds)
      None -> return DoNotRetry
    end
  end
  case http_date(value) do
    None -> Backoff
    Some(date) ->
      let seconds = DateTime.to_unix_secs(date) - DateTime.to_unix_secs(DateTime.utc_now())
      if seconds > 0 do
        RetryAfterSeconds(seconds)
      else
        RetryAfterSeconds(0)
      end
  end
end

fn http_error(status :: Int, headers :: Map<String, String>) -> ReplyError do
  let retry = case status do
    401 -> OpenConfigurationBreaker
    403 -> OpenConfigurationBreaker
    404 -> OpenConfigurationBreaker
    402 -> OpenBackgroundCreditBreaker
    429 -> rate_limit_retry(headers)
    502 -> rate_limit_retry(headers)
    503 -> rate_limit_retry(headers)
    _ -> DoNotRetry
  end
  reply_error(HttpStatus(status), retry)
end

pub fn transport_error(error :: String) -> ReplyError do
  if String.starts_with(error, "TIMEOUT_") do
    reply_error(TimedOut, Backoff)
  else if String.starts_with(error, "RESPONSE_TOO_LARGE:") do
    reply_error(ResponseTooLarge, DoNotRetry)
  else if Http.retry_class(:post, error) == "unsafe_retry" do
    # Only the caller can decide to start a new, potentially billable attempt.
    reply_error(TransportFailed, Backoff)
  else
    reply_error(TransportFailed, DoNotRetry)
  end
end

fn string_field(object :: Json, name :: String) -> String!String do
  Json.as_string(Json.object_get(object, name)?)
end

fn int_field(object :: Json, name :: String) -> Int!String do
  Json.as_int(Json.object_get(object, name)?)
end

fn has_value(object :: Json, key :: String) -> Bool do
  case Json.object_get(object, key) do
    Ok(value) -> !Json.is_null(value)
    Err(_) -> false
  end
end

fn has_tools(message :: Json) -> Bool do
  if has_value(message, "function_call") do
    return true
  end
  case Json.object_get(message, "tool_calls") do
    Ok(value) -> !Json.is_null(value) && Json.array_length(value) != Ok(0)
    Err(_) -> false
  end
end

fn only_choice(body :: Json) -> Json!String do
  let choices = Json.object_get(body, "choices")?
  if Json.array_length(choices)? != 1 do
    return Err("expected one choice")
  end
  Json.array_get(choices, 0)
end

fn completed_message(choice :: Json) -> Json!ReplyError do
  if has_value(choice, "error") do
    return Err(reply_error(ProviderInterrupted, RetryOnce))
  end
  case string_field(choice, "finish_reason") do
    Ok("length") -> return Err(reply_error(Truncated, ReviseRequest))
    Ok("error") -> return Err(reply_error(ProviderInterrupted, RetryOnce))
    Ok("content_filter") -> return Err(reply_error(Refused, DoNotRetry))
    Ok("tool_calls") -> return Err(reply_error(UnexpectedToolCall, DoNotRetry))
    Ok("function_call") -> return Err(reply_error(UnexpectedToolCall, DoNotRetry))
    Ok("stop") -> ()
    _ -> return Err(invalid_response())
  end
  let message = case Json.object_get(choice, "message") do
    Ok(value) -> value
    Err(_) -> return Err(invalid_response())
  end
  if string_field(message, "role") != Ok("assistant") do
    return Err(invalid_response())
  end
  if has_value(message, "refusal") do
    return Err(reply_error(Refused, DoNotRetry))
  end
  if has_tools(message) do
    return Err(reply_error(UnexpectedToolCall, DoNotRetry))
  end
  Ok(message)
end

fn metadata(body :: Json, requested_model :: String) -> (String, String, Json)!String do
  let id = string_field(body, "id")?
  let model = string_field(body, "model")?
  let provider = string_field(body, "provider")?
  let usage = Json.object_get(body, "usage")?
  let prompt_tokens = int_field(usage, "prompt_tokens")?
  let completion_tokens = int_field(usage, "completion_tokens")?
  if model != requested_model
    || id == ""
    || provider == ""
    || prompt_tokens < 0
    || completion_tokens < 0 do
    return Err("invalid completion metadata")
  end
  Ok((id, provider, usage))
end

pub fn llm_reply_choice(response :: HttpResponse) -> (Json, Json)!ReplyError do
  if response.status != 200 do
    return Err(http_error(response.status, response.headers))
  end
  let body = case Json.parse(response.body) do
    Ok(value) -> value
    Err(_) -> return Err(invalid_response())
  end
  case Json.object_get(body, "error") do
    Ok(error) when !Json.is_null(error) ->
      case int_field(error, "code") do
        Ok(code) when code >= 400 && code < 600 -> return Err(http_error(code, response.headers))
        _ -> return Err(reply_error(ProviderInterrupted, RetryOnce))
      end
    _ -> ()
  end
  case only_choice(body) do
    Ok(choice) -> Ok((body, choice))
    Err(_) -> Err(invalid_response())
  end
end

pub fn llm_reply_metadata(body :: Json, requested_model :: String) -> (String, String, Json)!ReplyError do
  Result.map_err(metadata(body, requested_model), fn _ -> invalid_response() end)
end

## Decode the provider envelope and preserve the original content string.
pub fn decode_reply_text(response :: HttpResponse,
  requested_model :: String,
  latency_ms :: Int) -> Completion<String>!ReplyError do
  let (body, choice) = llm_reply_choice(response)?
  let message = completed_message(choice)?
  let (id, provider, usage) = llm_reply_metadata(body, requested_model)?
  let content = case string_field(message, "content") do
    Ok(value) -> value
    Err(_) -> return Err(reply_error(InvalidContent, DoNotRetry))
  end
  Ok(Completion {
    content: content,
    id: id,
    model: requested_model,
    provider: provider,
    usage: usage,
    latency_ms: latency_ms
  })
end

fn decode_object_content(raw :: String) -> Json!Unit do
  let content = String.trim(raw)
  if !String.starts_with(content, "{") do
    return Err(())
  end
  Result.map_err(Json.parse(content), fn _ -> () end)
end

pub fn decode_reply<T>(response :: HttpResponse,
  requested_model :: String,
  latency_ms :: Int,
  decode_content :: Fun(Json) -> T!Unit) -> Completion<T>!ReplyError do
  let raw = decode_reply_text(response, requested_model, latency_ms)?
  let invalid = reply_error(InvalidContent, DoNotRetry)
  let object = Result.map_err(decode_object_content(raw.content), fn _ -> invalid end)?
  let content = Result.map_err(decode_content(object), fn _ -> invalid end)?
  Ok(Completion {
    content: content,
    id: raw.id,
    model: raw.model,
    provider: raw.provider,
    usage: raw.usage,
    latency_ms: raw.latency_ms
  })
end
