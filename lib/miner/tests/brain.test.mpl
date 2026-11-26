from Brain import BrainConfig, BrainObservation, brain_window_elapsed, mine_brain_window
from Miner import Cluster
from MinerTokens import max_body_bytes, render

fn row(id :: Int, scope :: String, body :: String) -> BrainObservation do
  BrainObservation { line_id: id, scope: scope, body: body, seen_ns: id + 100 }
end

fn config(mask :: Bool) -> BrainConfig do
  BrainConfig { weight_percent: 50, branch_threshold: 3, mask: mask }
end

test("restores a parent literal and forks exact-width groups on constant children") do
  let logs = [
    "edge open through proxy alpha HTTPS",
    "edge open through proxy bravo HTTPS",
    "edge open through proxy charlie HTTPS",
    "edge open through proxy delta SOCKS5",
    "edge open through proxy echo SOCKS5",
    "edge open through proxy foxtrot SOCKS5"
  ]
    ++ (for _ in 0..6 do
      "edge shut down relay guest FTP"
    end)
  let rows = for pair in List.enumerate(logs) do
    row(Tuple.first(pair), "", Tuple.second(pair))
  end
  let groups = mine_brain_window(rows, config(true))
  assert_eq(List.length(groups), 3)
  for group in groups do
    case group.cluster.id do
      1 ->
        assert_eq(render(group.cluster.tokens), "edge open through proxy <*> HTTPS")
        assert_eq(group.line_ids, [0, 1, 2])
        assert_eq(group.cluster.count, 3)
        assert_eq(group.cluster.first_seen_ns, 100)
      4 ->
        assert_eq(render(group.cluster.tokens), "edge open through proxy <*> SOCKS5")
        assert_eq(group.line_ids, [3, 4, 5])
      7 -> assert_eq(render(group.cluster.tokens), "edge shut down relay guest FTP")
      _ -> assert(false)
    end
  end
end

test("shares masking and preserves width, scope, and oversized singleton semantics") do
  let oversized = String.repeat("a", max_body_bytes() + 1)
  let rows = [
    row(0, "info", "127.0.0.1 12"),
    row(1, "info", "192.0.2.1 14"),
    row(2, "warn", "192.0.2.1 14"),
    row(3, "info", "15"),
    row(4, "info", oversized),
    row(5, "info", oversized)
  ]
  let groups = mine_brain_window(rows, config(true))
  assert_eq(List.length(groups), 5)
  let repeated = List.head(List.filter(groups, fn group -> group.cluster.count == 2 end))
  assert_eq(repeated.line_ids, [0, 1])
  assert_eq(render(repeated.cluster.tokens), "<*> <*>")
  let unmasked = mine_brain_window(List.take(rows, 2), config(false))
  assert_eq(List.length(unmasked), 2)
  assert_eq(List.head(unmasked).cluster.count, 1)
end

test("uses a half-open 60-second arrival window") do
  assert(!brain_window_elapsed(42, 60000000041))
  assert(brain_window_elapsed(42, 60000000042))
  assert(brain_window_elapsed(42, 130000000042))
  assert_eq(List.length(mine_brain_window([], config(true))), 0)
end
