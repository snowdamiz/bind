from AppProfile import ProfileRepository, Observation, begin_profile_observation, observe_app_profile
from IncrementalCheckout import RepositoryScope, RepositoryResponse, CheckoutCommit, open_archive_checkout
from LlmClient import production_endpoint

fn require_int(value :: String) -> Int!String do
  Option.ok_or(String.to_int(value), "gate expected an integer")
end

fn absent_file(_scope :: RepositoryScope, request :: String, _limit :: Int) -> RepositoryResponse!String do
  if !String.starts_with(request, "/contents/") do
    return Err("gate expected a commit-pinned contents lookup")
  end
  Ok(RepositoryResponse { status: 404, body: "" })
end

fn fixture_paths(_repo :: ProfileRepository) -> List<String>!String do
  if Env.get("GATE_EXPECT_FALLBACK", "") != "yes" do
    return Err("route fallback ran despite an indexed route")
  end
  let fillers = for i in 0..60 do
    "/route#{i}"
  end
  Ok(["/subscriptions", "/workspaces", "/customers/12345", "/private?token=fixture",
      "//outside", "/subscriptions"] ++ fillers)
end

fn command(pool :: PoolHandle, args :: List<String>) -> String!String do
  let action = List.get(args, 1)
  if action == "migrate" do
    let _ = Jobs.migrate(pool)?
    Ok("migrated")
  else
    let repo = ProfileRepository {
      project_id: require_int(List.get(args, 2))?,
      repo_id: require_int(List.get(args, 3))?
    }
    if action == "begin" do
      let cursor = begin_profile_observation(pool, repo)?
      Ok(Option.unwrap_or(cursor, "unlinked"))
    else
      let cursor = List.get(args, 4)
      let checkout = open_archive_checkout(Env.get("GATE_CHECKOUTS", ""),
        CheckoutCommit {
          repository: RepositoryScope { installation_id: 10, repository_id: require_int(List.get(args, 5))? },
          sha: List.get(args, 6)
        }, None)?
      let result = observe_app_profile(pool, repo, cursor, checkout, absent_file, Some("README.md"),
        2, action == "observe", ["fixture/us"], fixture_paths)?
      case result do
        Queued -> Ok("queued")
        Reused -> Ok("reused")
        Superseded -> Ok("superseded")
      end
    end
  end
end

fn run() -> String!String do
  let pool = Pool.open(Env.get("GATE_DATABASE_URL", ""), 1, 2, 3_000)?
  let result = command(pool, Env.args())
  Pool.close(pool)
  result
end

fn main() do
  if !String.starts_with(production_endpoint(), "http://127.0.0.1:") do
    panic("the app profile gate requires loopback")
  end
  case run() do
    Ok(result) -> println(result)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
