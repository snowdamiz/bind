fn on_connect(conn, path, _headers) do
  if path == "/ws" do
    Ws.join(conn, "fixture")
    Ws.send(conn, "ready")
    1
  else
    0
  end
end

fn on_message(_conn, message) do
  if message == "start" do
    send(Process.whereis("publisher"), "start")
  end
end

fn on_close(_conn, _code, _reason) do
  ()
end

actor publisher(frames :: Int) do
  receive do
    _ ->
      for sequence in 1..(frames + 1) do
        Timer.sleep(1000)
        let failures = Ws.broadcast("fixture", "{\"seq\":#{sequence}}")
        println("published #{sequence} #{failures}")
      end
  end
end

fn main() do
  Process.register("publisher", spawn(publisher, Env.get_int("GATE_SECONDS", 600)))
  Ws.serve(on_connect, on_message, on_close, 0)
  while true do
    Timer.sleep(60000)
  end
end
