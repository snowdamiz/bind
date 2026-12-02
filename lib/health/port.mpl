pub fn valid_port(port :: Int) -> Bool do
  port > 0 && port <= 65535
end
