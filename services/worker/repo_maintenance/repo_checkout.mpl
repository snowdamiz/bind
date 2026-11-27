from Bindings.CheckoutFs import admit_tarball, evict, lease, release, sweep

pub struct TarballAdmissionTarget do
  repository_id :: Int
  commit_sha :: String
end

pub struct StagedTarballReceipt do
  repository_id :: String
  commit_sha :: String
  attempt_id :: String
  checkout_directory :: String
end

pub type TarballAdmission do
  TarballPublished
  TarballAlreadyAvailable
  TarballRestageRequired
  TarballAdmissionRetry
end

## The sandbox caller must keep live durable attempt and project authority
## fenced across this call. The receipt must be bound to that authorized
## handoff on this host, and the launcher must have relinquished the stage.
## The configured private root and shared cache convey no project authority.
pub fn admit_authorized_tarball(root :: String,
  target :: TarballAdmissionTarget,
  receipt :: StagedTarballReceipt) -> TarballAdmission!String do
  let repository_id = "#{target.repository_id}"
  if target.repository_id <= 0 || repository_id != receipt.repository_id
    || target.commit_sha != receipt.commit_sha do
    return Err("staged tarball receipt does not match the authorized target")
  end
  case admit_tarball(Bytes.from_utf8(root),
    Bytes.from_utf8(repository_id),
    Bytes.from_utf8(target.commit_sha),
    Bytes.from_utf8(receipt.attempt_id),
    Bytes.from_utf8(receipt.checkout_directory)) do
    0 -> Ok(TarballPublished)
    1 -> Ok(TarballAlreadyAvailable)
    2 -> Ok(TarballRestageRequired)
    -2 -> Ok(TarballAdmissionRetry)
    -3 -> Err("invalid staged tarball receipt")
    _ -> Err("staged tarball admission could not complete")
  end
end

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

# Prove project access to this repository and commit before taking a lease.
# Publishers leave admitted directories and their parent positions in place.
# The lease pins the exact directory against local cleanup until use returns.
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
