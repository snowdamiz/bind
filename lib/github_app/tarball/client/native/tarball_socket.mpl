@native("bind_tarball_socket_exchange")
pub fn exchange(path :: Bytes,
  request :: Bytes,
  connect_timeout_ms :: Int,
  write_timeout_ms :: Int,
  read_timeout_ms :: Int,
  total_timeout_ms :: Int) -> String!String
