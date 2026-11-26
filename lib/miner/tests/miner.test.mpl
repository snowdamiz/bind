from Miner import Miner, capacity, cluster_count, new_miner, observe
from MinerTokens import Token, TokenKind, max_body_bytes, render, tokenize

fn tokens(body :: String) -> List<Token> do
  case tokenize(body) do
    Some(items) -> items
    None ->
      assert(false)
      []
  end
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
