from IncrementalCheckout import (
  Checkout,
  CheckoutCommit,
  FullSyncReason,
  IncrementalResult,
  RepositoryResponse,
  RepositoryScope,
  RepositoryTransport,
  advance_checkout,
  open_archive_checkout,
  read_checkout_file,
  read_verified_checkout_file
)
from TreeGate import tree_case

fn loopback(repository :: RepositoryScope,
  target :: String,
  limit :: Int) -> RepositoryResponse!String do
  if repository.installation_id != 9007199254740993
    || repository.repository_id != 9007199254740995 do
    panic("request used the wrong repository scope")
  end
  let origin = Env.get("BIND_INCREMENTAL_ORIGIN", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin) do
    panic("the gate only accepts a loopback origin")
  end
  let response = Http.build(:get, "#{origin}/repos/fixture/project#{target}")
    |> Http.max_response_bytes(limit)
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.send()?
  Ok(RepositoryResponse { status: response.status, body: response.body })
end

fn read_without_http(_repository :: RepositoryScope,
  target :: String,
  _limit :: Int) -> RepositoryResponse!String do
  panic("local checkout lookup attempted HTTP for #{target}")
end

fn assert_file(checkout :: Checkout, path :: String, expected :: Bytes) -> Unit!String do
  case read_checkout_file(checkout, path, read_without_http)? do
    Some(bytes) ->
      if !Bytes.secure_equals(bytes, expected) do
        return Err("wrong bytes for #{path}")
      end
      Ok(())
    None -> Err("missing #{path}")
  end
end

fn assert_omitted(checkout :: Checkout, path :: String) -> Unit!String do
  case read_checkout_file(checkout, path, read_without_http)? do
    None -> Ok(())
    Some(_) -> Err("unexpected file #{path}")
  end
end

fn commit(sha :: String) -> CheckoutCommit do
  CheckoutCommit {
    repository: RepositoryScope {
      installation_id: 9007199254740993,
      repository_id: 9007199254740995
    },
    sha: sha
  }
end

fn primary_update(parent :: Checkout, head :: CheckoutCommit) -> String!String do
  case advance_checkout(parent, head, false, loopback)? do
    Updated(checkout, paths) ->
      if checkout.commit.sha != head.sha || List.length(paths) != 6 do
        return Err("checkout did not report the six changed paths at the pinned head")
      end
      assert_file(checkout, "src/edit.ts", Bytes.from_utf8("edited\n"))?
      assert_file(checkout, "src/sp ace?#%é.swift", Bytes.empty())?
      assert_file(checkout, "src/renamed.mjs", Bytes.from_hex("0001ff5c")?)?
      assert_file(checkout,
        "src/stable.ts",
        Result.map_err(Bytes.repeat(255, 70000), fn _ -> "test bytes" end)?)?
      assert_file(checkout, "src/empty.ts", Bytes.empty())?
      assert_omitted(checkout, "src/old.js")?
      assert_omitted(checkout, "src/deleted.ts")?
      assert_omitted(checkout, "src/moved-out.ts")?
      assert_omitted(checkout, "Vendor/moved-out.ts")?
      assert_file(parent, "src/edit.ts", Bytes.from_utf8("before\n"))?
      assert_file(parent, "src/old.js", Bytes.from_utf8("old name\n"))?
      case advance_checkout(checkout, head, false, read_without_http)? do
        Updated(_, []) -> Ok("three-fetch")
        _ -> Err("repeat of the head should be a no-op")
      end
    _ -> Err("expected an incremental checkout")
  end
end

fn full_sync_reason(reason :: FullSyncReason) -> String do
  case reason do
    ForcePush -> "forced"
    NonFastForward -> "non-fast-forward"
    CompareUnavailable -> "compare-unavailable"
    CompareFileLimit -> "compare-cap"
    SourceFileLimit -> "source-cap"
    ContentsIdentityMismatch -> "contents-mismatch"
  end
end

fn verify() -> String!String do
  let mode = Env.get("BIND_INCREMENTAL_CASE", "")
  let base = commit("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
  let head = commit("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
  if String.starts_with(mode, "tree-") do
    let pinned = if mode == "tree-invalid-sha" do commit("refs/heads/main") else head end
    case tree_case(mode, pinned, loopback) do
      Ok(message) -> return Ok(message)
      Err(reason) -> return Ok("error #{reason}")
    end
  end
  let parent = open_archive_checkout(Env.get("BIND_INCREMENTAL_CACHE", ""),
    base,
    Some("fixture-project-a"))?
  if mode == "verified-cache" do
    let bytes = read_verified_checkout_file(parent, "src/edit.ts",
      "90be1f3056c4f471f977a28497b8d4b392c55a02", 7, read_without_http)?
    return Bytes.to_utf8(bytes)
  end
  if String.starts_with(mode, "verified-") do
    let size = if mode == "verified-wrong-size" do 8 else 7 end
    case read_verified_checkout_file(parent, "src/edit.ts",
      "7663aa741bec2b1328630882586fb7a2cbc8a255", size, loopback) do
      Ok(bytes) -> return Bytes.to_utf8(bytes)
      Err(reason) -> return Ok("error #{reason}")
    end
  end
  if mode == "three-fetch" do
    return primary_update(parent, head)
  end
  if mode == "invalid-read" do
    case read_checkout_file(parent, "src/../escape.ts", read_without_http) do
      Err(reason) -> return Ok("error #{reason}")
      Ok(_) -> return Err("checkout accepted a traversal path")
    end
  end
  let target = case mode do
    "invalid-sha" -> commit("refs/heads/main")
    "wrong-repo" -> CheckoutCommit {
      sha: head.sha,
      repository: RepositoryScope {
        installation_id: 9007199254740993,
        repository_id: 9007199254740996
      }
    }
    "wrong-installation" -> CheckoutCommit {
      sha: head.sha,
      repository: RepositoryScope {
        installation_id: 9007199254740994,
        repository_id: 9007199254740995
      }
    }
    _ -> head
  end
  case advance_checkout(parent, target, mode == "forced", loopback) do
    Err(reason) ->
      assert_file(parent, "src/edit.ts", Bytes.from_utf8("before\n"))?
      Ok("error #{reason}")
    Ok(FullSyncRequired(reason)) -> Ok(full_sync_reason(reason))
    Ok(Updated(checkout, paths)) ->
      case mode do
        "cap-boundary" -> Ok("updated #{List.length(paths)}")
        "tsconfig" ->
          assert_file(parent, "tsconfig.json", Bytes.from_utf8("{}\n"))?
          assert_file(checkout, "tsconfig.json",
            Bytes.from_utf8("""{"compilerOptions":{"paths":{"@log/*":["./src/*"]}}}"""))?
          if paths != ["tsconfig.json"] do
            return Err("expected one changed TypeScript config")
          end
          Ok("tsconfig")
        "file-limit" ->
          let bytes = Result.map_err(Bytes.repeat(255, 1048576), fn _ -> "test bytes" end)?
          assert_file(checkout, "src/edit.ts", bytes)?
          Ok("file-limit")
        "omitted-content" ->
          assert_omitted(checkout, "src/edit.ts")?
          assert_omitted(checkout, "src/old.js")?
          assert_omitted(checkout, "src/moved-out.ts")?
          Ok("omitted-content")
        "cold" ->
          case read_checkout_file(checkout, "src/cold.ts", loopback)? do
            Some(bytes) -> Bytes.to_utf8(bytes)
            None -> Err("cold checkout file missing")
          end
        "cold-mismatch" ->
          case read_checkout_file(checkout, "src/cold.ts", loopback) do
            Err(reason) -> Ok("error #{reason}")
            Ok(_) -> Err("cold checkout accepted forged blob bytes")
          end
        "chain" ->
          let next = commit("cccccccccccccccccccccccccccccccccccccccc")
          case advance_checkout(checkout, next, false, loopback)? do
            Updated(latest, []) ->
              assert_file(latest, "src/edit.ts", Bytes.from_utf8("edited\n"))?
              assert_omitted(latest, "src/deleted.ts")?
              Ok("chain")
            _ -> Err("expected empty second overlay")
          end
        _ -> Err("unexpected incremental result")
      end
  end
end

fn main() do
  case verify() do
    Ok(message) -> println(message)
    Err(reason) -> panic(reason)
  end
end
