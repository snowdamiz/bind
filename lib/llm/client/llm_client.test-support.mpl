pub fn fixture_preflight(route :: LlmRoute,
  input :: CompletionInput,
  enabled :: Bool,
  verify :: Fun(String) -> Unit!PreparationError) -> String!PreparationError do
  let prepared = prepare_request(route, input, enabled, verify)?
  Ok(prepared.body)
end

pub fn fixture_production_limits() -> (String, Int) do
  (production_endpoint(), production_timeout_ms())
end

pub fn fixture_complete<T>(port :: Int,
  route :: LlmRoute,
  input :: CompletionInput,
  api_key :: String,
  timeout_ms :: Int,
  decode :: Fun(Json) -> T!Unit) -> Completion<T>!LlmError do
  if port < 1 || port > 65535 || timeout_ms < 1 || timeout_ms > 2_000 do
    panic("invalid loopback fixture configuration")
  end
  let verified = prepare_request(route,
    input,
    true,
    fn body -> case Json.parse(body) do
      Ok(_) -> Ok(())
      Err(_) -> Err(GuardRejected)
    end end)
  case verified do
    Ok(prepared) ->
      send_completion(prepared,
        api_key,
        "http://127.0.0.1:#{port}/api/v1/chat/completions",
        timeout_ms,
        decode)
    Err(error) -> Err(PreparationRejected(error))
  end
end
