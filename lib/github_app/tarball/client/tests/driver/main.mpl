from TarballClient import (
  TarballTarget,
  VerifiedTarballRedirect,
  TarballSocketConfig,
  tarball_socket_config,
  request_tarball_checkout,
  TarballHandoffError
)

fn code(error :: TarballHandoffError) -> String do
  case error do
    InvalidTarballRequest -> "invalid-request"
    InvalidTarballSocketConfig -> "invalid-config"
    TarballSocketTimeout -> "socket-timeout"
    TarballSocketIo -> "socket-io"
    InvalidTarballReceipt -> "invalid-receipt"
    TarballLauncherRejected(rejected) ->
      case rejected do
        LauncherInput -> "INPUT"
        LauncherTimeout -> "TIMEOUT"
        LauncherExtractor -> "EXTRACTOR"
        LauncherReceipt -> "RECEIPT"
        LauncherIo -> "IO"
        LauncherCleanup -> "CLEANUP"
        LauncherStaging -> "STAGING"
      end
  end
end

fn run(path :: String, repository :: String, scenario :: String) do
  let sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let config = tarball_socket_config()
  let socket = TarballSocketConfig {
    path: path,
    connect_timeout_ms: config.connect_timeout_ms,
    write_timeout_ms: config.write_timeout_ms,
    read_timeout_ms: if scenario == "read-budget" do
      100
    else
      config.read_timeout_ms
    end,
    total_timeout_ms: case scenario do
      "total-budget" -> 100
      "invalid-config" -> 0
      _ -> config.total_timeout_ms
    end
  }
  let location = "https://codeload.github.com/owner/#{repository}/legacy.tar.gz/#{sha}?token=disposable%2Fprivate-signature=="
  let redirect = VerifiedTarballRedirect {
    location: case scenario do
      "invalid-location" -> location <> "\nextra"
      "oversized-location" -> String.repeat("x", 4097)
      _ -> location
    end
  }
  let target = TarballTarget {
    repository_id: if scenario == "invalid-id" do
      0
    else
      9007199254740995
    end,
    owner: if scenario == "invalid-owner" do
      "owner/member"
    else
      "owner"
    end,
    repository_name: repository,
    commit_sha: if scenario == "invalid-sha" do
      "aaaaaaaaaa"
    else
      sha
    end
  }
  case request_tarball_checkout(redirect, target, socket) do
    Ok(receipt) ->
      println("#{receipt.repository_id} #{receipt.commit_sha} #{receipt.attempt_id} #{receipt.checkout_directory}")
    Err(error) ->
      IO.eprintln(code(error))
      Process.exit(1)
  end
end

fn main() do
  case Env.args() do
    [_, path, repository, scenario] -> run(path, repository, scenario)
    _ -> Process.exit(2)
  end
end
