from Bindings.CheckoutFs import lease, release, sweep

pub fn expire_checkouts(root :: String, now_ms :: Int) -> Int!String do
  if now_ms < 86400000 do
    return Err("invalid checkout sweep time")
  end
  let result = sweep(Bytes.from_utf8(root), now_ms - 86400000)
  case result do
    -2 -> Err("checkout sweep already running")
    -1 -> Err("checkout sweep could not complete")
    _ -> Ok(result)
  end
end

# Publishers leave admitted directories and their parent positions in place.
# The lease pins the exact directory against the local sweep until use returns.
pub fn with_checkout<T>(root :: String,
  repository :: Int,
  sha :: String,
  use_checkout :: Fun(String) -> T!String) -> Option<T>!String do
  let fd = lease(Bytes.from_utf8(root), Bytes.from_utf8("#{repository}"), Bytes.from_utf8(sha))
  case fd do
    -2 -> Ok(None)
    -1 -> Err("checkout admission failed")
    _ ->
      let result = use_checkout("#{root}/#{repository}/#{sha}")
      let _ = release(fd)
      Result.map(result, fn value -> Some(value) end)
  end
end
