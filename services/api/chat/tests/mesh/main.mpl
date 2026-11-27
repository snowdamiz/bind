from Chat.Route import load_chat_context, start_chat_live
from Chat.Storage import ChatMessage

fn context(request :: Request, pool :: PoolHandle) -> Response do
  let project = Option.unwrap_or(String.to_int(Option.unwrap_or(Request.param(request, "project"),
      "")),
    0)
  let thread = Option.unwrap_or(Request.param(request, "thread"), "")
  case load_chat_context(pool, Request.header(request, "Cookie"), project, thread) do
    Ok(messages) ->
      let encoded = for message in messages do
        Json.encode(json { ordinal: message.ordinal, text: message.content })
      end
      HTTP.response(200, "[" <> String.join(encoded, ",") <> "]")
    Err(_) -> HTTP.response(404, "null")
  end
end

fn run() -> Unit!String do
  let pool = Pool.open(Env.get("DATABASE_URL", ""), 1, 4, 1500)?
  Process.install_shutdown_signals()
  start_chat_live(pool, "https://app.bind.example", Env.get_int("CHAT_WS_PORT", 0))?
  HTTP.router()
    |> HTTP.on_get("/healthz", fn(_request) -> HTTP.response(200, "null") end)
    |> HTTP.on_get("/context/:project/:thread", fn(request) -> context(request, pool) end)
    |> HTTP.serve(Env.get_int("CHAT_HTTP_PORT", 0))
  Pool.close(pool)
  Ok(())
end

fn main() do
  case run() do
    Ok(()) -> ()
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
  end
end
