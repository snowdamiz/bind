from Brain import BrainConfig, BrainObservation, brain_window_elapsed, mine_brain_window
from Miner import Cluster
from MinerTokens import TokenKind, max_body_bytes, render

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

test("root weight is inclusive and longest pattern wins before frequency") do
  let rows = [
    row(0, "", "always red alpha"),
    row(1, "", "always red beta"),
    row(2, "", "always blue alpha"),
    row(3, "", "always blue beta")
  ]
  let at_boundary = mine_brain_window(rows, BrainConfig { weight_percent: 50, branch_threshold: 2, mask: true })
  assert_eq(List.length(at_boundary), 4)
  let above = mine_brain_window(rows, BrainConfig { weight_percent: 51, branch_threshold: 2, mask: true })
  assert_eq(List.length(above), 1)
  assert_eq(render(List.head(above).cluster.tokens), "always <*> <*>")

  # At equal root lengths, prefer the more frequent position.
  let ties = [row(0, "", "always red"), row(1, "", "always red"),
    row(2, "", "always blue"), row(3, "", "always blue")]
  let groups = mine_brain_window(ties, BrainConfig { weight_percent: 50, branch_threshold: 2, mask: true })
  assert_eq(List.length(groups), 1)
  assert_eq(render(List.head(groups).cluster.tokens), "always <*>")
end

test("keeps each member's exact lexer trace with its final group") do
  let first = "é at=[26/Nov/2026:14:38:27 +0000],done"
  let second = "é at=[07/Feb/2025:01:02:03 -0500],done"
  let rows = [row(3, "message", first), row(9, "message", second)]
  let groups = mine_brain_window(rows, config(true))
  assert_eq(List.length(groups), 1)
  let group = List.head(groups)
  assert_eq(group.line_ids, [3, 9])
  assert_eq(group.cluster.id, 4)
  assert_eq(group.cluster.first_seen_ns, 103)
  assert_eq(group.cluster.count, 2)
  assert_eq(render(group.cluster.tokens), "é at=<*>,done")
  assert_eq(List.length(group.traces), 2)
  for pair in List.enumerate(group.traces) do
    let (index, trace) = pair
    case trace do
      Some(spans) ->
        let stamp = List.get(spans, 3)
        assert_eq(List.length(spans), 6)
        assert_eq(stamp.start, 7)
        assert_eq(stamp.stop, 35)
        assert(stamp.token.kind == TokenKind.Time)
        let raw = Bytes.from_utf8((List.get(rows, index)).body)
        case Bytes.slice(raw, stamp.start, stamp.stop - stamp.start) do
          Ok(bytes) ->
            let expected = if index == 0 do
              "[26/Nov/2026:14:38:27 +0000]"
            else
              "[07/Feb/2025:01:02:03 -0500]"
            end
            case Bytes.to_utf8(bytes) do
              Ok(text) -> assert_eq(text, expected)
              Err(_) -> assert(false)
            end
          Err(_) -> assert(false)
        end
      None -> assert(false)
    end
  end
  let unmasked = List.head(mine_brain_window([row(3, "message", first)], config(false)))
  case List.head(unmasked.traces) do
    Some(spans) ->
      let stamp = List.get(spans, 3)
      assert_eq(stamp.start, 7)
      assert_eq(stamp.stop, 35)
      assert(stamp.token.kind == TokenKind.Literal)
      assert_eq(stamp.token.text, "[26/Nov/2026:14:38:27 +0000]")
    None -> assert(false)
  end
end

test("retains bounded UTF-8 samples and distinguishes empty traces from rejection") do
  let prefix = "a" <> String.repeat("é", 255)
  let body = prefix <> "é"
  let repeated = for i in 0..21 do
    row(i, "message", body)
  end
  let rows = repeated ++ [
    row(21, "object:key", ""),
    row(22, "object:key", ""),
    row(23, String.repeat("s", max_body_bytes() + 1), ""),
    row(24, "message", String.repeat("x ", 129)),
    row(25, "message", String.repeat("a", max_body_bytes() + 1))
  ]
  let groups = mine_brain_window(rows, config(true))
  assert_eq(List.length(groups), 5)
  for group in groups do
    assert_eq(group.cluster.count, List.length(group.line_ids))
    assert_eq(List.length(group.traces), List.length(group.line_ids))
    case group.cluster.id do
      1 ->
        assert_eq(group.cluster.count, 21)
        assert_eq(List.length(group.cluster.samples), 20)
        for sample in group.cluster.samples do
          assert_eq(sample, prefix)
          assert_eq(Bytes.length(Bytes.from_utf8(sample)), 511)
        end
        ()
      22 ->
        assert_eq(group.line_ids, [21, 22])
        assert_eq(List.length(group.cluster.tokens), 0)
        for trace in group.traces do
          case trace do
            Some(items) -> assert_eq(List.length(items), 0)
            None -> assert(false)
          end
        end
        ()
      _ ->
        assert_eq(group.cluster.count, 1)
        assert_eq(List.length(group.cluster.samples), 0)
        assert_eq(render(group.cluster.tokens), "<*>")
        case List.head(group.traces) do
          None -> ()
          Some(_) -> assert(false)
        end
    end
  end
end

test("window decision remains exact near the signed Int upper boundary") do
  assert(!brain_window_elapsed(9223371976854775808, 9223372036854775807))
  assert(brain_window_elapsed(9223371976854775807, 9223372036854775807))
  assert(!brain_window_elapsed(0, 59999999999))
end

test("recomputes remaining child cardinality after every low-cardinality fork") do
  let rows = [
    row(0, "", "fixed anchor amber red finish"),
    row(1, "", "fixed anchor amber blue finish"),
    row(2, "", "fixed anchor amber blue finish"),
    row(3, "", "fixed anchor bronze green finish"),
    row(4, "", "fixed anchor bronze yellow finish"),
    row(5, "", "fixed anchor bronze yellow finish")
  ]
  let groups = mine_brain_window(rows, BrainConfig { weight_percent: 75, branch_threshold: 3, mask: true })
  # The four-value second child is initially too wide, but after the
  # first child forks it has only two values in each new branch.
  assert_eq(List.length(groups), 4)
  for group in groups do
    case group.cluster.id do
      1 ->
        assert_eq(group.line_ids, [0])
        assert_eq(render(group.cluster.tokens), "fixed anchor amber red finish")
      2 ->
        assert_eq(group.line_ids, [1, 2])
        assert_eq(render(group.cluster.tokens), "fixed anchor amber blue finish")
      4 ->
        assert_eq(group.line_ids, [3])
        assert_eq(render(group.cluster.tokens), "fixed anchor bronze green finish")
      5 ->
        assert_eq(group.line_ids, [4, 5])
        assert_eq(render(group.cluster.tokens), "fixed anchor bronze yellow finish")
      _ -> assert(false)
    end
  end
end
