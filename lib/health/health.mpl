from Port import valid_port

pub fn serve_health(service_name :: String, default_port :: Int) do
  let port = case String.to_int(Env.get("HTTP_PORT", "#{default_port}")) do
    Some(value) -> value
    None -> 0
  end
  if !valid_port(port) do
    io_eprintln("#{service_name}: HTTP_PORT must be an integer from 1 to 65535")
    Process.exit(1)
  end
  let body = json { status: "ok", name: service_name }
  let health = fn(_request :: Request) -> HTTP.response(200, body) end
  let address = Env.get("HTTP_BIND_ADDRESS", "::")
  Process.install_shutdown_signals()
  HTTP.router()
    |> HTTP.on_get("/healthz", health)
    |> HTTP.serve_on(address, port)
  if !Process.shutdown_requested() do
    Process.exit(1)
  end
end
