from Session import allow_browser_mutation, matches_app_origin

pub fn browser_response(request :: Request,
  app_origin :: String,
  status :: Int,
  body :: String,
  extra_headers :: Map<String, String>) -> Response do
  let headers = Map.put(Map.put(extra_headers, "Cache-Control", "no-store"), "Vary", "Origin")
  let headers = if matches_app_origin(app_origin, Request.header(request, "Origin")) do
    headers
      |> Map.put("Access-Control-Allow-Origin", app_origin)
      |> Map.put("Access-Control-Allow-Credentials", "true")
  else
    headers
  end
  HTTP.response_with_headers(status, body, headers)
end

pub fn browser_error(request :: Request,
  app_origin :: String,
  status :: Int,
  code :: String,
  message :: String,
  fix :: String) -> Response do
  let details = json { code: code, message: message, fix: fix }
  browser_response(request, app_origin, status, json { error: details }, %{})
end

pub fn browser_unavailable(request :: Request, app_origin :: String) -> Response do
  browser_error(request,
    app_origin,
    503,
    "sign_in_unavailable",
    "Sign-in is temporarily unavailable.",
    "Try again.")
end

pub fn browser_post_rejection(request :: Request, app_origin :: String) -> Option<Response> do
  let origin = Request.header(request, "Origin")
  if !matches_app_origin(app_origin, origin) do
    return Some(browser_error(request,
      app_origin,
      403,
      "origin_mismatch",
      "This request did not come from the Bind web app.",
      "Send the request from the app origin."))
  end
  if !allow_browser_mutation(app_origin, origin, Request.header(request, "Content-Type")) do
    return Some(browser_error(request,
      app_origin,
      415,
      "json_required",
      "This request must contain JSON.",
      "Send Content-Type: application/json."))
  end
  None
end
