from BrowserHttp import browser_response, browser_error, browser_unavailable, browser_post_rejection
from MagicLink import (
  MagicLinkConfig,
  ResolveVerifiedAddress,
  new_browser_nonce,
  valid_browser_nonce,
  send_magic_link,
  single_address
)

pub struct ConfirmedMagicLink do
  set_cookie :: String
  return_to :: String
end

pub type MagicLinkConfirmation do
  EmailSignedIn(ConfirmedMagicLink)
  EmailOtherBrowser
  EmailExpired
  EmailConfirmationLimited
end

pub type MagicLinkAdmission do
  DeliverMagicLink
  SuppressMagicLink
  LimitMagicLinkRequest
end

pub type AdmitMagicLink = Fun(Request, String) -> Result<MagicLinkAdmission, String>

# Return the cookie only after link consumption and session issuance commit.
pub type ConfirmMagicLink = Fun(Request, String, Option<String>) -> Result<MagicLinkConfirmation, String>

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

fn string_field(body :: Json, key :: String) -> Result<String, String> do
  Json.as_string(Json.object_get(body, key)?)
end

actor deliver(config :: MagicLinkConfig,
  email :: String,
  nonce :: String,
  return_to :: String,
  resolve_verified :: ResolveVerifiedAddress) do
  case send_magic_link(config, email, nonce, return_to, resolve_verified) do
    Ok(_) -> ()
    Err(_) -> io_eprintln("magic link delivery failed")
  end
end

fn accept_request(config :: MagicLinkConfig,
  resolve_verified :: ResolveVerifiedAddress,
  request :: Request,
  email :: String,
  return_to :: String,
  delivery :: Bool) -> Response do
  let nonce = case browser_nonce(request) do
    Some(value) -> Ok(value)
    None -> new_browser_nonce()
  end
  case nonce do
    Ok(value) ->
      if delivery do
        let _ = spawn(deliver, config, email, value, return_to, resolve_verified)
      end
      # The token expires 15 minutes after the asynchronous delivery actor inserts it.
      let cookie = "#{cookie_name()}=#{value}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=1800"
      browser_response(request,
        config.app_origin,
        202,
        json { status: "check_your_inbox" },
        %{"Set-Cookie" => cookie, "Referrer-Policy" => "no-referrer"})
    Err(_) -> browser_unavailable(request, config.app_origin)
  end
end

fn read_link_request(request :: Request) -> Result<(String, String), String> do
  let body = Json.parse(Request.body(request))?
  let email = String.trim(string_field(body, "email")?)
  let return_to = case string_field(body, "return_to") do
    Ok(path) -> path
    Err(_) -> "/"
  end
  Ok((email, return_to))
end

fn request_magic_link(config :: MagicLinkConfig,
  resolve_verified :: ResolveVerifiedAddress,
  admit :: AdmitMagicLink,
  request :: Request) -> Response do
  let origin = config.app_origin
  case browser_post_rejection(request, origin) do
    Some(rejection) -> return rejection
    None -> ()
  end
  case read_link_request(request) do
    Ok((email, return_to)) ->
      if !single_address(email) do
        return browser_error(request,
          origin,
          422,
          "email_invalid",
          "That does not look like an email address.",
          "Check the address and send it again.")
      end
      case admit(request, email) do
        Ok(DeliverMagicLink) -> accept_request(config,
          resolve_verified,
          request,
          email,
          return_to,
          true)
        Ok(SuppressMagicLink) -> accept_request(config,
          resolve_verified,
          request,
          email,
          return_to,
          false)
        Ok(LimitMagicLinkRequest) -> browser_error(request,
          origin,
          429,
          "rate_limited",
          "Too many sign-in links were requested.",
          "Wait an hour, or continue with GitHub.")
        Err(_) -> browser_unavailable(request, origin)
      end
    Err(_) -> browser_error(request,
      origin,
      400,
      "invalid_request",
      "The sign-in request is invalid.",
      "Send a JSON object with an email address.")
  end
end

fn read_token(request :: Request) -> Result<String, String> do
  let body = Json.parse(Request.body(request))?
  string_field(body, "token")
end

fn confirm_magic_link(app_origin :: String,
  confirm :: ConfirmMagicLink,
  request :: Request) -> Response do
  case browser_post_rejection(request, app_origin) do
    Some(rejection) -> return rejection
    None -> ()
  end
  case read_token(request) do
    Ok(token) ->
      case confirm(request, token, browser_nonce(request)) do
        Ok(EmailSignedIn(signed_in)) -> browser_response(request,
          app_origin,
          200,
          json { return_to: signed_in.return_to },
          %{"Set-Cookie" => signed_in.set_cookie, "Referrer-Policy" => "no-referrer"})
        Ok(EmailOtherBrowser) -> browser_error(request,
          app_origin,
          403,
          "login_link_other_browser",
          "This link was requested from another browser.",
          "Open it in the browser where you asked for it.")
        Ok(EmailExpired) -> browser_error(request,
          app_origin,
          410,
          "login_link_expired",
          "This sign-in link has expired or was already used.",
          "Ask for a new link.")
        Ok(EmailConfirmationLimited) -> browser_error(request,
          app_origin,
          429,
          "rate_limited",
          "Too many sign-in confirmations were attempted.",
          "Wait ten minutes before trying again.")
        Err(_) -> browser_unavailable(request, app_origin)
      end
    Err(_) -> browser_error(request,
      app_origin,
      400,
      "invalid_request",
      "The confirmation request is invalid.",
      "Open the link from the sign-in email again.")
  end
end

pub fn register_magic_link_routes(router :: Router,
  config :: MagicLinkConfig,
  resolve_verified :: ResolveVerifiedAddress,
  admit :: AdmitMagicLink,
  confirm :: ConfirmMagicLink) -> Router do
  let email = fn(request :: Request) -> request_magic_link(config,
    resolve_verified,
    admit,
    request) end
  let confirmation = fn(request :: Request) -> confirm_magic_link(config.app_origin,
    confirm,
    request) end
  router
    |> HTTP.on_post("/v1/auth/email", email)
    |> HTTP.on_post("/v1/auth/email/confirm", confirmation)
end
