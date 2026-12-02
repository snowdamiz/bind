from Miner import (
  Miner,
  capacity,
  cluster_count,
  new_miner,
  observe,
  observe_traced,
  route_count,
  sample_prefix
)
from MinerMatch import (
  extra_slot_evidence,
  headless_anchor_floor,
  same_token,
  terminal_slot_evidence
)
from MinerTokens import (
  Token,
  TokenKind,
  TokenSpan,
  max_body_bytes,
  render,
  tokenize,
  tokenize_spanned,
  tokenize_with_masking,
  whitespace_width
)

fn tokens(body :: String) -> List<Token> do
  case tokenize(body) do
    Some(items) -> items
    None ->
      assert(false)
      []
  end
end

test("token identity includes kind, exact text and adjacency") do
  let base = Token { kind: TokenKind.Literal, text: "<*>", space_before: true }
  assert(same_token(base, base))
  assert(!same_token(base, Token { kind: TokenKind.Wildcard, text: "<*>", space_before: true }))
  assert(!same_token(base, Token { kind: TokenKind.Literal, text: "<**>", space_before: true }))
  assert(!same_token(base, Token { kind: TokenKind.Literal, text: "<*>", space_before: false }))
end

test("masks numeric, UUID, hex and both IP forms before routing") do
  let left = "17 083d32f5-5ab9-4058-be0a-1da1b2553ff3 deadbeef 192.0.2.11"
  let right = "-3.50 5282daf0-32a0-4709-aa4d-6da8fbd4ad7f fa5cba7e 2001:db8::1"
  let kinds = List.map(tokens(left), fn item -> item.kind end)
  assert(kinds == [TokenKind.Number, TokenKind.Uuid, TokenKind.Hex, TokenKind.Ip])
  let (state, first) = observe(new_miner(), "", left, 10)
  let (_, next) = observe(state, "", right, 20)
  assert_eq(next.id, first.id)
  assert_eq(next.first_seen_ns, 10)
  assert_eq(next.count, 2)
  assert_eq(render(next.tokens), "<*> <*> <*> <*>")
end

test("recognizes timestamp formats across spaces and keeps adjacent literals") do
  for value in ["2026-11-26T14:38:27.123Z", "Nov  6 14:38:27", "26/Nov/2026:14:38:27 +0000"] do
    let parsed = tokens(value <> " débit=2.5e2ms")
    assert(List.head(parsed).kind == TokenKind.Time)
    assert_eq(render(parsed), "<*> débit=<*>ms")
  end
end

test("quotes and balanced JSON form one token each, while bracket labels stay literal") do
  let parsed = tokens("[app] label='a \\' b' payload={\"a\": [\"}\", true]}")
  assert_eq(render(parsed), "[app] label=<*> payload=<*>")
  assert(List.get(parsed, 3).kind == TokenKind.Quoted)
  assert(List.last(parsed).kind == TokenKind.JsonValue)
  assert_eq(render(tokens("[app] key='unterminated")), "[app] key='unterminated")
end

test("keeps unsupported length and first-token changes and formatter scopes apart") do
  let (miner, first) = observe(new_miner(), "", "job red completed", 1)
  let (miner, edited) = observe(miner, "", "job blue completed", 2)
  let (miner, longer) = observe(miner, "", "job blue completed successfully", 3)
  let (miner, prefix) = observe(miner, "", "task blue completed", 4)
  let (_, scoped) = observe(miner, "debug", "job blue completed", 5)
  assert_eq(edited.id, first.id)
  assert_eq(render(edited.tokens), "job <*> completed")
  assert(longer.id != first.id)
  assert(prefix.id != first.id)
  assert(scoped.id != first.id)
end

test("recovers a changed first word through a stable suffix") do
  let (miner, first) = observe(new_miner(), "", "red worker queue saturated", 1)
  let (miner, second) = observe(miner, "", "blue worker queue saturated", 2)
  let (miner, third) = observe(miner, "", "green worker queue saturated", 3)
  let (_, different) = observe(miner, "", "green queue saturated", 4)
  assert_eq(second.id, first.id)
  assert_eq(third.id, first.id)
  assert_eq(third.count, 3)
  assert_eq(render(third.tokens), "<*> worker queue saturated")
  assert(different.id != first.id)
end

test("aligns a variable-length value before a shared field") do
  let (miner, first) = observe(new_miner(), "", "worker stopped reason=lost lease host=edge", 1)
  let (miner, second) = observe(miner,
    "",
    "worker stopped reason=upstream host= delayed host=edge",
    2)
  let (miner, third) = observe(miner, "", "worker stopped reason=timeout host=edge", 3)
  let (_, different_key) = observe(miner, "", "worker stopped cause=timeout host=edge", 4)
  assert_eq(second.id, first.id)
  assert_eq(third.id, first.id)
  assert_eq(render(third.tokens), "worker stopped reason=<*> host=edge")
  assert(different_key.id != first.id)
end

test("keeps a terminal text span after a colon and separates appended assignments") do
  let (miner, first) = observe(new_miner(),
    "",
    "worker flush failed for req_18452: closed connection",
    1)
  let (miner, second) = observe(miner,
    "",
    "worker flush failed for displaced: lease expired unexpectedly",
    2)
  let (miner, third) = observe(miner, "", "worker flush failed for req_92abc: retry", 3)
  let (_, different) = observe(miner, "", "worker flush failed for req_03143: closed stage=1", 4)
  assert_eq(second.id, first.id)
  assert_eq(third.id, first.id)
  assert_eq(render(third.tokens), "worker flush failed for <*>: <*>")
  assert(different.id != first.id)
end

test("masks prefixed identifiers and leaves short suffixed literals intact") do
  let parsed = tokens("req_84c23 req_1247 phase_2 latency=7µs")
  assert(List.head(parsed).kind == TokenKind.Identifier)
  assert(List.get(parsed, 1).kind == TokenKind.Identifier)
  assert_eq(render(parsed), "<*> <*> phase_2 latency=<*>µs")
end

test("keeps a structured terminal value separate from appended free text") do
  let (miner, first) = observe(new_miner(), "", "worker queue delays retry=12", 1)
  let (_, next) = observe(miner, "", "worker queue delays retry=12 exhausted", 2)
  assert(first.id != next.id)
end

test("an explicit terminal colon supports a short two-word diagnostic label") do
  let (state, first) = observe(new_miner(), "", "executor diagnostics: lost", 1)
  let (state, second) = observe(state, "", "executor diagnostics: connection reset unexpectedly", 2)
  let (state, third) = observe(state, "", "executor diagnostics: timeout", 3)
  let (_, assignment) = observe(state, "", "executor diagnostics: timeout phase=3", 4)
  assert_eq(first.id, second.id)
  assert_eq(first.id, third.id)
  assert_eq(render(third.tokens), "executor diagnostics: <*>")
  assert(assignment.id != first.id)
end

test("two independently anchored values can vary without losing a terminal label") do
  let (miner, first) = observe(new_miner(), "", "shipment west delayed: unable to load", 1)
  let (miner, second) = observe(miner, "", "shipment north delayed: carrier offline", 2)
  let (miner, third) = observe(miner, "", "shipment central delayed: retry", 3)
  let (miner, other_label) = observe(miner, "", "shipment east canceled: carrier offline", 4)
  let (miner, assignment) = observe(miner, "", "shipment east delayed: retry region=eu", 5)
  let (_, scoped) = observe(miner, "other", "shipment east delayed: retry", 6)
  assert_eq(first.id, second.id)
  assert_eq(first.id, third.id)
  assert_eq(render(third.tokens), "shipment <*> delayed: <*>")
  assert(first.id != other_label.id)
  assert(first.id != assignment.id)
  assert(first.id != scoped.id)
end

test("a right-aligned literal pair anchors a span before a varying final slot") do
  let (miner, first) = observe(new_miner(), "", "forward message payload using relay east", 1)
  let (miner, second) = observe(miner, "", "forward noisy line with details using relay west", 2)
  let (miner, third) = observe(miner, "", "forward brief using relay north", 3)
  let (miner, unrelated) = observe(miner, "", "forward brief through relay north", 4)
  let (_, repeated) = observe(miner, "", "forward value using relay south", 5)
  assert_eq(first.id, second.id)
  assert_eq(first.id, third.id)
  assert_eq(first.id, repeated.id)
  assert_eq(render(repeated.tokens), "forward <*> using relay <*>")
  assert(first.id != unrelated.id)
end

test("plain static endings and literals separating typed fields stay distinct") do
  let (miner, ready) = observe(new_miner(), "", "gateway node ready", 1)
  let (miner, stopped) = observe(miner, "", "gateway node stopped", 2)
  let (miner, again) = observe(miner, "", "gateway node ready", 3)
  let (miner, accepted) = observe(miner, "", "batch 23 accepted 17", 4)
  let (miner, rejected) = observe(miner, "", "batch 42 rejected 15", 5)
  let (miner, confirmed) = observe(miner, "", "batch 19 accepted 31", 6)
  let (miner, opaque) = observe(miner, "", "connection terminated unexpectedly", 7)
  let (_, unrelated) = observe(miner, "", "disk exhausted completely", 8)
  assert(ready.id != stopped.id)
  assert_eq(again.id, ready.id)
  assert(accepted.id != rejected.id)
  assert_eq(confirmed.id, accepted.id)
  assert(opaque.id != unrelated.id)
end

test("a final untyped value can generalize with independent typed and literal anchors") do
  let (miner, first) = observe(new_miner(), "", "transfer 17 delivered target east", 1)
  let (miner, second) = observe(miner, "", "transfer 42 delivered target west", 2)
  let (_, third) = observe(miner, "", "transfer 85 delivered target north", 3)
  assert_eq(first.id, second.id)
  assert_eq(first.id, third.id)
  assert_eq(render(third.tokens), "transfer <*> delivered target <*>")
  assert(!terminal_slot_evidence(1, true, false))
  assert(!terminal_slot_evidence(3, false, false))
  assert(terminal_slot_evidence(2, true, false))
  assert(terminal_slot_evidence(0, false, true))
end

test("extra fixed wildcard needs independent observed literal evidence") do
  assert(!extra_slot_evidence(0, 2, false))
  assert(!extra_slot_evidence(1, 1, false))
  assert(extra_slot_evidence(1, 2, false))
  assert(!extra_slot_evidence(2, 0, true))
  assert(extra_slot_evidence(1, 1, true))
end

test("class-masked leading values share a short stable suffix but plain text does not") do
  let (miner, first) = observe(new_miner(), "", "391 queue drained", 1)
  let (miner, halted) = observe(miner, "", "655 queue halted", 2)
  let (miner, second) = observe(miner, "", "request_47129 queue drained", 3)
  let (miner, third) = observe(miner, "", "826 queue drained", 4)
  let (_, literal) = observe(miner, "", "manual queue drained", 5)
  assert_eq(first.id, second.id)
  assert_eq(first.id, third.id)
  assert_eq(render(third.tokens), "<*> queue drained")
  assert(first.id != halted.id)
  assert(first.id != literal.id)
  assert_eq(headless_anchor_floor(true, true), 2)
  assert_eq(headless_anchor_floor(true, false), 3)
  assert_eq(headless_anchor_floor(false, true), 3)
end

test("equal similarity chooses the oldest id and merges only disagreements") do
  let (miner, first) = observe(new_miner(), "", "job alpha red east idle", 1)
  let (miner, other) = observe(miner, "", "job beta blue west busy", 2)
  let (_, matched) = observe(miner, "", "job alpha blue now done", 3)
  assert(other.id != first.id)
  assert_eq(matched.id, first.id)
  assert_eq(render(matched.tokens), "job alpha <*> <*> <*>")
end

fn fill(miner :: Miner, index :: Int) -> Miner do
  if index == capacity() do
    return miner
  end
  let (next, _) = observe(miner, "scope #{index}", "job completed", index)
  fill(next, index + 1)
end

test("evicts the least recently observed cluster, prunes its route and preserves newer ids") do
  assert_eq(capacity(), 256)
  let filled = fill(new_miner(), 0)
  let (miner, refreshed) = observe(filled, "scope 0", "job completed", 300)
  let (miner, added) = observe(miner, "new", "job completed", 301)
  let (miner, kept) = observe(miner, "scope 0", "job completed", 302)
  let (miner, reinserted) = observe(miner, "scope 1", "job completed", 303)
  assert_eq(cluster_count(filled), capacity())
  assert_eq(cluster_count(miner), capacity())
  assert_eq(refreshed.id, 1)
  assert_eq(kept.id, refreshed.id)
  assert_eq(kept.count, 3)
  assert(reinserted.id > added.id)
  assert_eq(reinserted.count, 1)
end

fn fill_samples(miner :: Miner, index :: Int) -> Miner do
  if index == 26 do
    return miner
  end
  let (next, _) = observe(miner, "", "job #{index} completed", index)
  fill_samples(next, index + 1)
end

test("retains the first twenty samples and leaves oversized observations untracked") do
  let (miner, sampled) = observe(fill_samples(new_miner(), 1), "", "job 26 completed", 26)
  let (miner, oversized) = observe(miner, "", String.repeat("a", max_body_bytes() + 1), 27)
  let (miner, too_many_tokens) = observe(miner, "", String.repeat("a ", 129), 28)
  assert_eq(sampled.count, 26)
  assert_eq(sampled.first_seen_ns, 1)
  assert_eq(List.length(sampled.samples), 20)
  assert_eq(List.head(sampled.samples), "job 1 completed")
  assert_eq(List.last(sampled.samples), "job 20 completed")
  assert_eq(cluster_count(miner), 1)
  assert(oversized.samples == [])
  assert(oversized.id != too_many_tokens.id)
  assert_eq(render(oversized.tokens), "<*>")
end

test("UTF-8 whitespace widths and joined syntax match the scorer's byte domain") do
  assert_eq(whitespace_width(32, -1, -1), 1)
  assert_eq(whitespace_width(13, -1, -1), 1)
  assert_eq(whitespace_width(194, 160, -1), 2)
  assert_eq(whitespace_width(194, 133, -1), 2)
  assert_eq(whitespace_width(225, 154, 128), 3)
  assert_eq(whitespace_width(226, 128, 138), 3)
  assert_eq(whitespace_width(226, 128, 168), 3)
  assert_eq(whitespace_width(226, 129, 159), 3)
  assert_eq(whitespace_width(227, 128, 128), 3)
  assert_eq(whitespace_width(226, 128, 139), 0)
  assert_eq(whitespace_width(194, -1, -1), 0)
  assert_eq(whitespace_width(44, -1, -1), 0)
  assert_eq(whitespace_width(61, -1, -1), 0)
end

fn spans(body :: String, mask :: Bool) -> List<TokenSpan> do
  case tokenize_spanned(body, mask) do
    Some(items) -> items
    None ->
      assert(false)
      []
  end
end

fn byte_text(body :: String, start :: Int, stop :: Int) -> String do
  case Bytes.slice(Bytes.from_utf8(body), start, stop - start) do
    Ok(value) ->
      case Bytes.to_utf8(value) do
        Ok(text) -> text
        Err(_) ->
          assert(false)
          ""
      end
    Err(_) ->
      assert(false)
      ""
  end
end

fn span_text(body :: String, item :: TokenSpan) -> String do
  byte_text(body, item.start, item.stop)
end

test("colon-joined numeric values retain literal labels and exact unit spans") do
  let body = "latency:-6.3ms elapsed:+.7µs target:https://example.com"
  let traced = spans(body, true)
  let raw = List.map(traced, fn item -> span_text(body, item) end)
  assert(raw == [
      "latency",
      ":",
      "-6.3",
      "ms",
      "elapsed",
      ":",
      "+.7",
      "µs",
      "target:https://example.com"
    ])
  assert(List.get(traced, 2).token.kind == TokenKind.Number)
  assert(List.get(traced, 6).token.kind == TokenKind.Number)
  let off = spans(body, false)
  assert(List.map(off, fn item -> span_text(body, item) end) == raw)
  assert(List.map(off, fn item -> item.token.text end) == raw)
  let (state, first) = observe(new_miner(), "", "elapsed:6ms completed", 1)
  let (_, second) = observe(state, "", "elapsed:-42ms completed", 2)
  assert_eq(first.id, second.id)
  assert_eq(render(second.tokens), "elapsed:<*>ms completed")
end

test("reports exactly original byte spans for class masks and literal neighbors") do
  let body = "é latency=7µs,quoted=\"a b\" payload={\"a\":[1,2]} <*>"
  let traced = spans(body, true)
  let raw = List.map(traced, fn item -> span_text(body, item) end)
  assert_eq(List.head(traced).start, 0)
  assert_eq(List.head(traced).stop, 2)
  assert_eq((List.get(traced, 1)).start, 4)
  assert(raw == [
      "é",
      "latency",
      "=",
      "7",
      "µs",
      ",",
      "quoted",
      "=",
      "\"a b\"",
      "payload",
      "=",
      "{\"a\":[1,2]}",
      "<*>"
    ])
  assert(List.get(traced, 3).token.kind == TokenKind.Number)
  assert(List.get(traced, 8).token.kind == TokenKind.Quoted)
  assert(List.get(traced, 11).token.kind == TokenKind.JsonValue)
  assert(List.last(traced).token.kind == TokenKind.Literal)
  let unmasked = spans(body, false)
  assert(List.map(unmasked, fn item -> span_text(body, item) end) == raw)
  assert(List.map(unmasked, fn item -> item.token.text end) == raw)
  let (_, cluster, observed) = observe_traced(new_miner(), "", body, 99, true)
  case observed do
    Some(items) ->
      assert(List.map(items, fn item -> span_text(body, item) end) == raw)
      assert_eq(render(cluster.tokens), render(tokens(body)))
    None -> assert(false)
  end
end

test("multi-token timestamps are a single byte span and no boundary is found by text search") do
  let body = "débit Nov  6 14:38:27 time=2026-11-26T14:38:27.123Z"
  let traced = spans(body, true)
  let raw = List.map(traced, fn item -> span_text(body, item) end)
  assert(raw == ["débit", "Nov  6 14:38:27", "time", "=", "2026-11-26T14:38:27.123Z"])
  assert(List.get(traced, 1).token.kind == TokenKind.Time)
  assert(List.last(traced).token.kind == TokenKind.Time)
end

test("bracketed Apache dates mask as one complete original byte span") do
  let stamp = "[26/Nov/2026:14:38:27 +0000]"
  let body = "é at=" <> stamp <> ",done"
  let traced = spans(body, true)
  let unmasked = spans(body, false)
  let expected = ["é", "at", "=", stamp, ",", "done"]
  assert_eq(List.length(traced), 6)
  assert(List.map(traced, fn item -> span_text(body, item) end) == expected)
  assert(List.map(unmasked, fn item -> span_text(body, item) end) == expected)
  assert(List.map(unmasked, fn item -> item.token.text end) == expected)
  let date = List.get(traced, 3)
  let plain = List.get(unmasked, 3)
  assert(date.token.kind == TokenKind.Time)
  assert(plain.token.kind == TokenKind.Literal)
  assert_eq(date.start, 7)
  assert_eq(date.stop, 35)
  assert_eq(plain.start, date.start)
  assert_eq(plain.stop, date.stop)
  assert_eq((List.get(traced, 4)).start, 35)
  assert_eq(render(tokens(body)), "é at=<*>,done")
  assert(List.head(tokens("[6/Nov/2026:00:00:00 -0530]")).kind == TokenKind.Time)
  assert(List.head(tokens(stamp <> " done")).kind == TokenKind.Time)
  # Canonical bracketed and historical unbracketed spellings route as Time,
  # even when they are the first token and span different byte widths.
  let (miner, first) = observe(new_miner(), "", stamp <> " completed", 1)
  let (miner, second) = observe(miner, "", "[07/Feb/2025:01:02:03 -0500] completed", 2)
  let (_, third) = observe(miner, "", "7/Feb/2025:01:02:03 +0000 completed", 3)
  assert_eq(second.id, first.id)
  assert_eq(third.id, first.id)
  assert_eq(third.count, 3)
end

test("malformed bracketed Apache candidates are not timestamp masks") do
  for body in [
    "[app]",
    "[26/Nov/2026:14:38:27 +0000",
    "[26/Bad/2026:14:38:27 +0000]",
    "[26/Nov/2026:14:38:27 +000]",
    "[26/Nov/2026:14:38:27 +00000]",
    "[26/Nov/2026:14:38:27 +0000x]",
    "[26/Nov/2026:14:38:27 +0000]suffix",
    "[32/Nov/2026:14:38:27 +0000]",
    "[26/Nov/2026:24:38:27 +0000]",
    "[26/Nov/2026:14:60:27 +0000]",
    "[26/Nov/2026:14:38:27 +0060]"
  ] do
    let parsed = tokens(body)
    assert(List.head(parsed).kind == TokenKind.Literal)
    assert(!List.contains(List.map(parsed, fn item -> item.kind end), TokenKind.Time))
  end
end

test("traces cover every non-whitespace byte in order in both mask modes") do
  for body in [
    "",
    "  ",
    "  é,=é\t🔔 ",
    "é [26/Nov/2026:14:38:27 +0000]\t7µs",
    "  quoted=\"a b\" payload={\"a\":[1,2]}\t"
  ] do
    let size = Bytes.length(Bytes.from_utf8(body))
    let masked = spans(body, true)
    let unmasked = spans(body, false)
    assert_eq(List.length(masked), List.length(unmasked))
    for mask in [true, false] do
      let items = spans(body, mask)
      let count = List.length(items)
      for i in 0..(count + 1) do
        let previous = if i == 0 do
          0
        else
          (List.get(items, i - 1)).stop
        end
        let start = if i == count do
          size
        else
          (List.get(items, i)).start
        end
        assert(0 <= previous && previous <= start && start <= size)
        assert(Regex.is_match(~r/\A\p{White_Space}*\z/, byte_text(body, previous, start)))
        if i < count do
          let item = List.get(items, i)
          let plain = List.get(unmasked, i)
          assert(start < item.stop && item.stop <= size)
          assert_eq(item.start, plain.start)
          assert_eq(item.stop, plain.stop)
          assert(item.token.space_before == (previous > 0 && start > previous))
          let value = span_text(body, item)
          if !mask do
            assert(item.token.kind == TokenKind.Literal)
          end
          if item.token.kind == TokenKind.Literal do
            assert_eq(item.token.text, value)
          end
        end
      end
      case tokenize_with_masking(body, mask) do
        Some(items_only) ->
          assert_eq(List.length(items_only), count)
          for i in 0..count do
            let plain = List.get(items_only, i)
            let traced = (List.get(items, i)).token
            assert(plain.kind == traced.kind)
            assert_eq(plain.text, traced.text)
            assert(plain.space_before == traced.space_before)
          end
          ()
        None -> assert(false)
      end
    end
  end
end

test("sample truncation respects the byte cap without splitting a Unicode scalar") do
  let prefix = "a" <> String.repeat("é", 255)
  let body = prefix <> "🔔"
  assert_eq(Bytes.length(Bytes.from_utf8(prefix)), 511)
  assert_eq(sample_prefix(body), prefix)
  assert_eq(sample_prefix("é"), "é")
  let (_, cluster) = observe(new_miner(), "", body, 1)
  assert_eq(List.head(cluster.samples), prefix)
end

test("route references stay bounded even after many evictions and oversized scopes") do
  let filled = fill(new_miner(), 0)
  assert_eq(route_count(filled), capacity() * 2)
  let (updated, _) = observe(filled, "extra", "job completed", 500)
  assert_eq(route_count(updated), capacity() * 2)
  assert_eq(Map.size(updated.branches), capacity() * 2)
  let (next, rejected, trace) = observe_traced(updated,
    String.repeat("a", 4097),
    "message",
    501,
    true)
  assert_eq(route_count(next), capacity() * 2)
  assert_eq(cluster_count(next), capacity())
  assert(rejected.samples == [])
  case trace do
    None -> ()
    Some(_) -> assert(false)
  end
end
