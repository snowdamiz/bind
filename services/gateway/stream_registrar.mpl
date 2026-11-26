from GatewayBatch import RegisterStream

pub fn http_registrar(origin :: String, token :: String) -> RegisterStream!String do
  let example = String.replace(origin, "{shard}", "0")
  if !Regex.is_match(~r/\A(?:https:\/\/[a-z0-9.-]+(?::[0-9]{1,5})?|http:\/\/127\.0\.0\.1:[0-9]{1,5})\z/,
    example)
    || !Regex.is_match(~r/\A[A-Za-z0-9._~+\/-]+=*\z/, token) do
    return Err("invalid loader registration configuration")
  end
  Ok(fn shard, gateway, boot -> register(origin, token, shard, gateway, boot) end)
end

fn register(origin :: String,
  token :: String,
  shard :: Int,
  gateway :: String,
  boot :: String) -> Int!String do
  let endpoint = String.replace(origin, "{shard}", String.from(shard))
    <> "/internal/streams/register"
  let payload = json { shard: shard, gateway_id: gateway, boot_id: boot }
  let request = Http.build(:post, endpoint)
    |> Http.header("authorization", "Bearer #{token}")
    |> Http.header("content-type", "application/json")
    |> Http.body_bytes(Bytes.from_utf8(Json.encode(payload)))
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(4096)
    |> Http.timeout(5000)
  case Http.send(request) do
    Ok(response) ->
      if response.status != 200 do
        return Err("loader rejected stream registration")
      end
      let body = Json.parse(response.body)?
      let floor = Json.as_string(Json.object_get(body, "flush_floor_ns")?)?
      case String.to_int(floor) do
        Some(ns) when ns >= 0 -> Ok(ns)
        _ -> Err("invalid stream registration floor")
      end
    Err(_) -> Err("loader stream registration failed")
  end
end
