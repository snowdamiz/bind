from GithubApp import InstallationRepository, RepositoryRead, mint_installation_token

fn authorize(client_id :: String, repository :: InstallationRepository) -> Bool!String do
  if Env.get("GITHUB_APP_GATE_AUTHORITY", "") == "error" do
    return Err("disposable authority failure")
  end
  Ok(client_id == "disposable-app-client"
    && repository.installation_id == 123
    && (repository.repository_id == 456 || repository.repository_id == 789))
end

fn main() do
  let origin = Env.get("GITHUB_APP_GATE_ORIGIN", "")
  let client_id = Env.get("GITHUB_APP_GATE_CLIENT_ID", "disposable-app-client")
  let installation = Option.unwrap_or(String.to_int(Env.get("GITHUB_APP_GATE_INSTALLATION", "123")),
    0)
  let repository = Option.unwrap_or(String.to_int(Env.get("GITHUB_APP_GATE_REPOSITORY", "456")), 0)
  let pem = case File.read(Env.get("GITHUB_APP_GATE_KEY", "")) do
    Ok(value) -> Bytes.from_utf8(value)
    Err(_) -> panic("disposable key unavailable")
  end
  let reference = InstallationRepository {
    installation_id: installation,
    repository_id: repository
  }
  let permissions = case Env.get("GITHUB_APP_GATE_PERMISSIONS", "sync") do
    "none" -> []
    "drift" -> [Contents, PullRequests]
    _ -> [Contents]
  end
  case mint_installation_token(origin, client_id, pem, reference, permissions, authorize) do
    Err(message) -> println(message)
    Ok((secret, expires_at)) ->
      let proof = Crypto.hmac_sha256_tag(secret, Bytes.from_utf8("disposable-bind-scope-proof"))
      Secret.destroy(secret)
      case proof do
        Ok(tag) -> println("minted #{expires_at} #{Bytes.to_hex(tag)}")
        Err(_) -> panic("could not prove possession of disposable token")
      end
  end
end
