from MagicLink import (
  MagicLinkConfig,
  ResolveVerifiedAddress,
  new_browser_nonce,
  valid_browser_nonce,
  send_magic_link
)

# The callback consumes the link, verifies the address still belongs to the user,
# and calls lib/session in one transaction. On commit it returns the session Set-Cookie.
pub type ConfirmMagicLink = Fun(String, String) -> Result<Option<String>, String>

fn cookie_name() -> String do
  "__Host-bind_magic_nonce"
end

fn browser_nonce(request :: Request) -> Option<String> do
  case Request.header(request, "Cookie") do
    None
    Some(header) ->
      let prefix = cookie_name() <> "="
      let cookies = List.map(String.split(header, ";"), String.trim)
      case List.filter(cookies, fn(cookie) -> String.starts_with(cookie, prefix) end) do
        [cookie] ->
          let value = String.slice(cookie, String.length(prefix), String.length(cookie))
          if valid_browser_nonce(value) do
            Some(value)
          else
            None
          end
        _ -> None
      end
  end
end

fn allowed_post(request :: Request, origin :: String) -> Bool do
  case (Request.header(request, "Origin"), Request.header(request, "Content-Type")) do
    (Some(source), Some(content_type)) ->
      let media_type = String.to_lower(String.trim(List.head(String.split(content_type, ";"))))
      Request.method(request) == "POST" && source == origin && media_type == "application/json"
    _ -> false
  end
end

fn string_field(request :: Request, key :: String) -> Result<String, String> do
  let body = Json.parse(Request.body(request))?
  Json.as_string(Json.object_get(body, key)?)
end

fn response(status :: Int, body :: String, cookie :: Option<String>) -> Response do
  let headers = %{"Cache-Control" => "no-store", "Referrer-Policy" => "no-referrer"}
  let headers = case cookie do
    Some(value) -> Map.put(headers, "Set-Cookie", value)
    None -> headers
  end
  HTTP.response_with_headers(status, body, headers)
end

fn invalid_link_response() -> Response do
  response(400,
    json { error: "invalid_or_expired_link", action: "request_new_link_in_this_browser" },
    None)
end

actor deliver(config :: MagicLinkConfig,
  email :: String,
  nonce :: String,
  resolve_verified :: ResolveVerifiedAddress) do
  case send_magic_link(config, email, nonce, resolve_verified) do
    Ok(_) -> ()
    Err(_) -> io_eprintln("magic link delivery failed")
  end
end

pub fn request_magic_link(config :: MagicLinkConfig,
  resolve_verified :: ResolveVerifiedAddress,
  request :: Request) -> Response do
  if !allowed_post(request, config.app_origin) do
    return response(403, json { error: "request_rejected" }, None)
  end
  case string_field(request, "email") do
    Err(_) -> response(400, json { error: "invalid_request" }, None)
    Ok(email) ->
      let nonce = case browser_nonce(request) do
        Some(nonce) -> Ok(nonce)
        None -> new_browser_nonce()
      end
      case nonce do
        Ok(nonce) ->
          let _ = spawn(deliver, config, email, nonce, resolve_verified)
          # Token expiry starts after the asynchronous delivery actor creates its row.
          let cookie = "#{cookie_name()}=#{nonce}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=1800"
          response(202, json { status: "check_your_inbox" }, Some(cookie))
        Err(_) -> response(503, json { error: "sign_in_unavailable" }, None)
      end
  end
end

pub fn confirm_magic_link(app_origin :: String,
  confirm :: ConfirmMagicLink,
  request :: Request) -> Response do
  if !allowed_post(request, app_origin) do
    return response(403, json { error: "request_rejected" }, None)
  end
  case (browser_nonce(request), string_field(request, "token")) do
    (None, _) -> invalid_link_response()
    (Some(nonce), Ok(token)) ->
      case confirm(token, nonce) do
        Ok(Some(session_cookie)) -> response(200,
          json { status: "signed_in" },
          Some(session_cookie))
        Ok(None) -> invalid_link_response()
        Err(_) -> response(503, json { error: "sign_in_unavailable" }, None)
      end
    _ -> response(400, json { error: "invalid_request" }, None)
  end
end

pub fn register_magic_link_routes(router :: Router,
  config :: MagicLinkConfig,
  resolve_verified :: ResolveVerifiedAddress,
  confirm :: ConfirmMagicLink) -> Router do
  let request_handler = fn(request :: Request) -> request_magic_link(config,
    resolve_verified,
    request) end
  let confirm_handler = fn(request :: Request) -> confirm_magic_link(config.app_origin,
    confirm,
    request) end
  router
    |> HTTP.on_post("/v1/auth/magic-link/request", request_handler)
    |> HTTP.on_post("/v1/auth/magic-link/confirm", confirm_handler)
end
