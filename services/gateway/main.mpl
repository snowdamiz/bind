from Gateway import serve_gateway

fn main() do
  serve_gateway(fn -> Monotonic.now_nanos() end)
end
