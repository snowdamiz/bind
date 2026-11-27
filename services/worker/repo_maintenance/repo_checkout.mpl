from Bindings.CheckoutFs import evict, lease, release, sweep

pub type CheckoutEviction do
  CheckoutEvictionComplete
  CheckoutEvictionRetry
end

# The lifecycle caller must prove the persisted repository ID has no active
# tenant links and hold the publication fence through this call. Keep the
# cleanup obligation pending on Retry or Err and recheck authority on replay.
pub fn evict_repository_checkouts(root :: String, repository_id :: String) -> CheckoutEviction!String do
  case evict(Bytes.from_utf8(root), Bytes.from_utf8(repository_id)) do
    0 -> Ok(CheckoutEvictionComplete)
    -2 -> Ok(CheckoutEvictionRetry)
    -3 -> Err("invalid checkout repository ID")
    _ -> Err("checkout eviction could not complete")
  end
end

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
