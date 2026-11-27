from Bindings.Rs256 import sign_jwt

pub type RedeliveryOutcome do
  Admitted
  Deferred
  Exhausted
  Oversized(String, Option<Int>)
  Requested(Int)
  Unconfirmed(Int, Option<Int>)
end

pub struct RedeliveryDecision do
  guid :: String
  outcome :: RedeliveryOutcome
end

pub struct ProviderPause do
  http_status :: Int
  retry_after :: String
  rate_limit_reset :: String
end

pub struct RedeliveryPage do
  decisions :: List<RedeliveryDecision>
  next_cursor :: Option<String>
  pause :: Option<ProviderPause>
end

type DeliveryStatus do
  Succeeded
  Failed
  TooLarge(String, Option<Int>)
end

struct Delivery do
  id :: Int
  guid :: String
  status :: DeliveryStatus
end

fn app_jwt(client_id :: String, private_key :: Bytes) -> String!String do
  let now = DateTime.to_unix_secs(DateTime.utc_now())
  let claims = json { iss: client_id, iat: now - 60, exp: now + 540 }
  let signed = sign_jwt(private_key, Bytes.from_utf8(Json.encode(claims)))
    |> Result.map_err(fn _ -> "GitHub App JWT signing failed" end)
  Result.map_err(Bytes.to_utf8(signed?), fn _ -> "GitHub App JWT signing failed" end)
end

fn app_request(method :: Atom, url :: String, jwt :: String) -> Int do
  Http.build(method, url)
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("Authorization", "Bearer #{jwt}")
    |> Http.header("User-Agent", "Bind")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.max_response_bytes(262144)
end

fn valid_cursor(value :: String) -> Bool do
  Regex.is_match(~r/\A(?:[A-Za-z0-9_.~=-]|%[0-9A-Fa-f]{2}){1,512}\z/, value)
end

fn next_cursor(link_header :: String, endpoint :: String) -> Option<String>!String do
  let links = List.filter(String.split(link_header, ","),
    fn value -> String.ends_with(String.trim(value), "rel=\"next\"") end)
  case links do
    [] -> Ok(None)
    [next] ->
      case Regex.captures(~r/\A<([^>]+)>;\s*rel="next"\z/, String.trim(next)) do
        None -> Err("invalid GitHub deliveries next link")
        Some(parts) ->
          let target = List.get(parts, 1)
          let prefix = endpoint <> "?"
          if !String.starts_with(target, prefix) do
            return Err("invalid GitHub deliveries next link")
          end
          let query = String.slice(target, String.length(prefix), String.length(target))
          let cursors = List.filter(String.split(query, "&"),
            fn part -> String.starts_with(part, "cursor=") end)
          case cursors do
            [param] ->
              let cursor = String.slice(param, 7, String.length(param))
              if valid_cursor(cursor) do
                Ok(Some(cursor))
              else
                Err("invalid GitHub deliveries cursor")
              end
            _ -> Err("invalid GitHub deliveries cursor")
          end
      end
    _ -> Err("multiple GitHub deliveries next links")
  end
end

fn field(value :: Json, name :: String) -> String!String do
  Json.as_string(Json.object_get(value, name)?)
end

fn oversized_status(value :: Json) -> DeliveryStatus!String do
  let event = field(value, "event")?
  if !Regex.is_match(~r/\A[a-z0-9_]{1,64}\z/, event) do
    return Err("invalid oversized GitHub delivery event")
  end
  let repository = Json.object_get(value, "repository_id")?
  if Json.is_null(repository) do
    return Ok(TooLarge(event, None))
  end
  let id = Json.as_int(repository)?
  if id <= 0 do
    return Err("invalid oversized GitHub delivery repository")
  end
  Ok(TooLarge(event, Some(id)))
end

fn decode_delivery(value :: Json) -> Delivery!String do
  let id = Json.as_int(Json.object_get(value, "id")?)?
  let guid = field(value, "guid")?
  let code = Json.object_get(value, "status_code")?
  let status = if Json.is_null(code) do
    0
  else
    Json.as_int(code)?
  end
  if id <= 0
    || !Regex.is_match(~r/\A[A-Za-z0-9-]{1,128}\z/, guid)
    || (status != 0 && (status < 100 || status > 599)) do
    return Err("invalid GitHub delivery")
  end
  let delivery_status = if status == 413 do
    oversized_status(value)?
  else if status >= 200 && status < 300 do
    Succeeded
  else
    Failed
  end
  Ok(Delivery { id: id, guid: guid, status: delivery_status })
end

fn decode_page(body :: String) -> List<Delivery>!String do
  let value = Json.parse(body)?
  let size = Json.array_length(value)?
  if size > 30 do
    return Err("GitHub deliveries page exceeds 30 entries")
  end
  Ok(for index in 0..size do
    decode_delivery(Json.array_get(value, index)?)?
  end)
end

fn reserve(pool :: PoolHandle, delivery :: Delivery) -> (String, Int, String, Option<Int>)!String do
  let (event, repository) = case delivery.status do
    TooLarge(name, Some(id)) -> (name, "#{id}")
    TooLarge(name, None) -> (name, "")
    _ -> ("", "")
  end
  let rows = Pool.query(pool,
    "SELECT decision, attempt, event_name, repository_id "
      <> "FROM public.reserve_github_redelivery($1, NULLIF($2, ''), NULLIF($3, '')::bigint)",
    [delivery.guid, event, repository])?
  case rows do
    [row] ->
      let attempt = Option.unwrap_or(String.to_int(Map.get(row, "attempt")), 0)
      Ok((Map.get(row, "decision"),
        attempt,
        Map.get(row, "event_name"),
        String.to_int(Map.get(row, "repository_id"))))
    _ -> Err("invalid GitHub redelivery reservation")
  end
end

fn response_header(response :: HttpResponse, name :: String) -> String do
  if Map.has_key(response.headers, name) do
    Map.get(response.headers, name)
  else
    ""
  end
end

fn provider_pause(response :: HttpResponse) -> Option<ProviderPause> do
  if List.contains([401, 403, 429], response.status) do
    Some(ProviderPause {
      http_status: response.status,
      retry_after: response_header(response, "retry-after"),
      rate_limit_reset: response_header(response, "x-ratelimit-reset")
    })
  else
    None
  end
end

fn decide(pool :: PoolHandle,
  endpoint :: String,
  jwt :: String,
  delivery :: Delivery) -> (RedeliveryOutcome, Option<ProviderPause>)!String do
  let (decision, attempt, event, repository) = reserve(pool, delivery)?
  case decision do
    "admitted" -> Ok((Admitted, None))
    "deferred" -> Ok((Deferred, None))
    "exhausted" -> Ok((Exhausted, None))
    "oversized" -> Ok((Oversized(event, repository), None))
    "reserved" when attempt >= 1 && attempt <= 3 ->
      let url = "#{endpoint}/#{delivery.id}/attempts"
      case Http.send(app_request(:post, url, jwt)) do
        Ok(response) when response.status == 202 -> Ok((Requested(attempt), None))
        Ok(response) -> Ok((Unconfirmed(attempt, Some(response.status)), provider_pause(response)))
        Err(_) -> Ok((Unconfirmed(attempt, None), None))
      end
    _ -> Err("invalid GitHub redelivery reservation")
  end
end

fn is_oversized(delivery :: Delivery) -> Bool do
  case delivery.status do
    TooLarge(_, _) -> true
    _ -> false
  end
end

fn has_success(deliveries :: List<Delivery>, guid :: String) -> Bool do
  List.any(deliveries, fn row -> row.guid == guid && row.status == Succeeded end)
end

fn process_page(pool :: PoolHandle,
  endpoint :: String,
  jwt :: String,
  deliveries :: List<Delivery>,
  seen :: Map<String, Bool>,
  decisions :: List<RedeliveryDecision>) -> (List<RedeliveryDecision>, Option<ProviderPause>)!String do
  case deliveries do
    [] -> Ok((decisions, None))
    delivery :: rest ->
      if Map.has_key(seen, delivery.guid) do
        return process_page(pool, endpoint, jwt, rest, seen, decisions)
      end
      let next_seen = Map.put(seen, delivery.guid, true)
      if has_success(deliveries, delivery.guid) do
        return process_page(pool, endpoint, jwt, rest, next_seen, decisions)
      end
      let candidate = List.find(deliveries,
        fn row -> row.guid == delivery.guid && is_oversized(row) end)
      let (outcome, pause) = decide(pool, endpoint, jwt, Option.unwrap_or(candidate, delivery))?
      let next_decisions = List.append(decisions,
        RedeliveryDecision { guid: delivery.guid, outcome: outcome })
      case pause do
        Some(_) -> Ok((next_decisions, pause))
        None -> process_page(pool, endpoint, jwt, rest, next_seen, next_decisions)
      end
  end
end

## Run one page for the 15-minute scheduler, starting with None. A paused page
## returns its input cursor so the scheduler can resume it after the provider delay.
## A committed reservation is spent even if the POST outcome is unknown.
pub fn run_redelivery_page(pool :: PoolHandle,
  origin :: String,
  client_id :: String,
  private_key :: Bytes,
  cursor :: Option<String>) -> RedeliveryPage!String do
  if (origin != "https://api.github.com"
    && !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin))
    || !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,128}\z/, client_id) do
    return Err("invalid GitHub App redelivery configuration")
  end
  # The provider's failure filter selects HTTP 400–599. A delivery with
  # no receiver response has no HTTP error status to match that filter.
  let query = case cursor do
    None -> "per_page=30"
    Some(value) when valid_cursor(value) -> "per_page=30&cursor=#{value}"
    _ -> return Err("invalid GitHub deliveries cursor")
  end
  let jwt = app_jwt(client_id, private_key)?
  let endpoint = origin <> "/app/hook/deliveries"
  let response = Result.map_err(Http.send(app_request(:get, "#{endpoint}?#{query}", jwt)),
    fn _ -> "GitHub deliveries transport failed" end)?
  case provider_pause(response) do
    Some(pause) -> return Ok(RedeliveryPage {
      decisions: [],
      next_cursor: cursor,
      pause: Some(pause)
    })
    None -> ()
  end
  if response.status != 200 do
    return Err("GitHub deliveries HTTP #{response.status}")
  end
  let following = next_cursor(response_header(response, "link"), endpoint)?
  let deliveries = Result.map_err(decode_page(response.body),
    fn _ -> "invalid GitHub deliveries response" end)?
  let (decisions, pause) = process_page(pool, endpoint, jwt, deliveries, Map.new(), [])
    |> Result.map_err(fn _ -> "GitHub redelivery reservation failed" end)?
  let resume = case pause do
    Some(_) -> cursor
    None -> following
  end
  Ok(RedeliveryPage { decisions: decisions, next_cursor: resume, pause: pause })
end
