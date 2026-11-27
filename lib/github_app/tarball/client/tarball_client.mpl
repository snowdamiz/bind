from RecordJson import JsonValue, parse_json_value
from TarballSocket import exchange

pub struct VerifiedTarballRedirect do
  location :: String
end

pub struct TarballTarget do
  repository_id :: Int
  owner :: String
  repository_name :: String
  commit_sha :: String
end

pub struct TarballSocketConfig do
  path :: String
  connect_timeout_ms :: Int
  write_timeout_ms :: Int
  read_timeout_ms :: Int
  total_timeout_ms :: Int
end

pub struct TarballHandoffReceipt do
  repository_id :: Int
  commit_sha :: String
  attempt_id :: String
  checkout_directory :: String
end

pub type TarballLauncherFailure do
  LauncherInput
  LauncherTimeout
  LauncherExtractor
  LauncherReceipt
  LauncherIo
  LauncherCleanup
  LauncherStaging
end

pub type TarballHandoffError do
  InvalidTarballRequest
  InvalidTarballSocketConfig
  TarballSocketTimeout
  TarballSocketIo
  InvalidTarballReceipt
  TarballLauncherRejected(TarballLauncherFailure)
end

pub fn tarball_socket_config() -> TarballSocketConfig do
  TarballSocketConfig {
    path: "/run/bind-worker-tarball.sock",
    connect_timeout_ms: 5000,
    write_timeout_ms: 4000,
    read_timeout_ms: 155000,
    total_timeout_ms: 160000
  }
end

fn request_bytes(redirect :: VerifiedTarballRedirect,
  target :: TarballTarget) -> Bytes!TarballHandoffError do
  let location = redirect.location
  let sha = target.commit_sha
  if target.repository_id <= 0
    || !Regex.is_match(~r/\A[A-Za-z0-9-]{1,100}\z/, target.owner)
    || !Regex.is_match(~r/\A[A-Za-z0-9._-]{1,100}\z/, target.repository_name)
    || target.repository_name == "."
    || target.repository_name == ".."
    || !Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha)
    || sha == "0000000000000000000000000000000000000000"
    || !Regex.is_match(~r/\A[!-~]{1,4096}\z/, location) do
    return Err(InvalidTarballRequest)
  end
  let request = Bytes.from_utf8("302\n#{target.repository_id}\n#{target.owner}\n#{target.repository_name}\n#{sha}\n#{location}\n")
  if Bytes.length(request) > 4608 do
    Err(InvalidTarballRequest)
  else
    Ok(request)
  end
end

fn launcher_error(code :: String) -> TarballHandoffError do
  case code do
    "TARBALL_HANDOFF_INPUT" -> TarballLauncherRejected(LauncherInput)
    "TARBALL_HANDOFF_TIMEOUT" -> TarballLauncherRejected(LauncherTimeout)
    "TARBALL_HANDOFF_EXTRACTOR" -> TarballLauncherRejected(LauncherExtractor)
    "TARBALL_HANDOFF_RECEIPT" -> TarballLauncherRejected(LauncherReceipt)
    "TARBALL_HANDOFF_IO" -> TarballLauncherRejected(LauncherIo)
    "TARBALL_HANDOFF_CLEANUP" -> TarballLauncherRejected(LauncherCleanup)
    "TARBALL_HANDOFF_STAGING" -> TarballLauncherRejected(LauncherStaging)
    _ -> InvalidTarballReceipt
  end
end

fn receipt_field(members :: List<(String, JsonValue)>,
  key :: String) -> String!TarballHandoffError do
  case List.filter(members, fn member -> Tuple.first(member) == key end) do
    [(_, JsonString(value))] -> Ok(value)
    _ -> Err(InvalidTarballReceipt)
  end
end

fn decode_receipt(reply :: String,
  target :: TarballTarget) -> TarballHandoffReceipt!TarballHandoffError do
  case parse_json_value(reply) do
    Ok(JsonObject([("error", JsonString(code))])) -> Err(launcher_error(code))
    Ok(JsonObject(members)) when List.length(members) == 4 ->
      let repository_id = receipt_field(members, "repository_id")?
      let sha = receipt_field(members, "commit_sha")?
      let attempt_id = receipt_field(members, "attempt_id")?
      let directory = receipt_field(members, "checkout_directory")?
      if repository_id != "#{target.repository_id}"
        || sha != target.commit_sha
        || !Regex.is_match(~r/\A[0-9a-f]{32}\z/, attempt_id)
        || !Regex.is_match(~r/\Abind-checkout-[A-Za-z0-9]{6}\z/, directory) do
        Err(InvalidTarballReceipt)
      else
        Ok(TarballHandoffReceipt {
          repository_id: target.repository_id,
          commit_sha: target.commit_sha,
          attempt_id: attempt_id,
          checkout_directory: directory
        })
      end
    _ -> Err(InvalidTarballReceipt)
  end
end

pub fn request_tarball_checkout(redirect :: VerifiedTarballRedirect,
  target :: TarballTarget,
  config :: TarballSocketConfig) -> TarballHandoffReceipt!TarballHandoffError do
  let request = request_bytes(redirect, target)?
  case exchange(Bytes.from_utf8(config.path),
    request,
    config.connect_timeout_ms,
    config.write_timeout_ms,
    config.read_timeout_ms,
    config.total_timeout_ms) do
    Ok(reply) -> decode_receipt(reply, target)
    Err("config") -> Err(InvalidTarballSocketConfig)
    Err("timeout") -> Err(TarballSocketTimeout)
    Err("receipt") -> Err(InvalidTarballReceipt)
    Err("request") -> Err(InvalidTarballRequest)
    Err(_) -> Err(TarballSocketIo)
  end
end
