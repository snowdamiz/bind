from IncrementalCheckout import (
  CheckoutCommit, RepositoryResponse, RepositoryScope, open_archive_checkout
)
from RepoSyncCoverage import (
  RepoSyncCoverage, RepoSyncCoveragePage, RepoSyncCoverageSlice,
  finish_inventory_coverage, produce_inventory_page
)
from RepoSyncInventory import (
  RepoSyncInventorySeal, record_repo_sync_inventory_page_in, seal_repo_sync_inventory_in
)
from RepoSyncInventoryTree import (
  RepoSyncInventoryTree, advance_inventory_tree, start_inventory_tree
)
from RepoSyncRun import RepoSyncRunKey

struct Slices do
  pages :: List<RepoSyncCoverageSlice>
end deriving(Json)

type Write do
  Record(RepoSyncCoveragePage, String)
  Seal(RepoSyncCoverage, String)
end

fn scope() -> RepositoryScope do
  RepositoryScope { installation_id: 9007199254740993, repository_id: 9223372036854775807 }
end

fn loopback(repository :: RepositoryScope, target :: String, limit :: Int) -> RepositoryResponse!String do
  let expected = scope()
  if repository.installation_id != expected.installation_id || repository.repository_id != expected.repository_id do
    return Err("unexpected fixture repository scope")
  end
  let origin = Env.get("GATE_ORIGIN", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin) do
    return Err("expected loopback fixture origin")
  end
  let response = Http.build(:get, "#{origin}#{target}")
    |> Http.max_response_bytes(limit)
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.send()?
  Ok(RepositoryResponse { status: response.status, body: response.body })
end

fn number(value :: String) -> Int!String do
  Option.ok_or(String.to_int(value), "expected a fixture integer")
end

fn apply(conn :: borrow PgConn, key :: RepoSyncRunKey, context :: String, write :: Write) -> String!String do
  case write do
    Record(page, output) ->
      record_repo_sync_inventory_page_in(conn, key, context, page.entries)?
      Ok(output)
    Seal(coverage, head) ->
      let seal = seal_repo_sync_inventory_in(conn, key, context, coverage.entry_count, coverage.digest)?
      if seal.head_sha != head do
        return Err("inventory seal has the wrong head")
      end
      Ok(Json.encode(RepoSyncInventorySeal.to_json(seal)))
  end
end

fn transaction(write :: Write) -> String!String do
  let context = Env.get("GATE_CONTEXT", "")
  let key = RepoSyncRunKey {
    revision: number(Env.get("GATE_REVISION", ""))?,
    project_id: 1, org_id: "00000000-0000-0000-0000-000000000001"
  }
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  Pg.begin(conn)?
  let output = case apply(conn, key, context, write) do
    Ok(output) ->
      Pg.commit(conn)?
      Ok(output)
    Err(error) ->
      let _ = Pg.rollback(conn)
      Err(error)
  end
  Pg.close(conn)
  output
end

fn run(args :: List<String>) -> String!String do
  let command = List.get(args, 1)
  let head = Env.get("GATE_HEAD", "")
  let commit = CheckoutCommit { repository: scope(), sha: head }
  if command == "start" do
    let tree = start_inventory_tree(commit, loopback)?
    return Ok(Json.encode(RepoSyncInventoryTree.to_json(tree)))
  end
  let tree = RepoSyncInventoryTree.from_json(File.read(List.get(args, 2))?)?
  case command do
    "advance" ->
      let advanced = advance_inventory_tree(tree, number(List.get(args, 3))?, loopback)?
      Ok(Json.encode(RepoSyncInventoryTree.to_json(advanced)))
    "page" ->
      let checkout = open_archive_checkout(Env.get("GATE_CACHE", ""), commit, None)?
      let page = produce_inventory_page(tree, checkout,
        number(List.get(args, 3))?, number(List.get(args, 4))?, loopback)?
      let output = Json.encode(RepoSyncCoverageSlice.to_json(page.coverage))
      if Env.get("GATE_CONTEXT", "") == "" do
        return Ok(output)
      end
      transaction(Record(page, output))
    "finish" | "seal" ->
      let slices = Slices.from_json(File.read(List.get(args, 3))?)?
      let coverage = finish_inventory_coverage(tree, slices.pages)?
      if command == "finish" do
        return Ok(Json.encode(json {
          entry_count: coverage.entry_count, total_bytes: coverage.total_bytes, digest: coverage.digest
        }))
      end
      transaction(Seal(coverage, tree.head_sha))
    _ -> Err("unknown coverage fixture command")
  end
end

fn main() do
  case run(Env.args()) do
    Ok(output) -> println(output)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
