from MinerTokens import Token, TokenKind, tokenize

pub struct Cluster do
  id :: Int
  count :: Int
  first_seen_ns :: Int
  tokens :: List<Token>
  samples :: List<String>
end

struct Entry do
  cluster :: Cluster
  root :: String
  branch :: String
  last_observation :: Int
end

pub struct Miner do
  branches :: Map<String, Map<String, List<Int>>>
  entries :: Map<Int, Entry>
  observation :: Int
end

pub fn new_miner() -> Miner do
  Miner { branches: Map.new(), entries: Map.new(), observation: 0 }
end

pub fn capacity() -> Int do
  256
end

pub fn cluster_count(miner :: Miner) -> Int do
  Map.size(miner.entries)
end

## Restore a persisted pattern in creation order. Drain breaks tied scores by cluster ID.
pub fn restore_cluster(miner :: Miner,
  scope :: String,
  branch :: String,
  tokens :: List<Token>) -> Miner do
  let id = miner.observation + 1
  let root = "#{List.length(tokens)}:#{scope}"
  let branches = branches_at(miner, root)
  let ids = if Map.has_key(branches, branch) do
    Map.get(branches, branch)
  else
    []
  end
  let cluster = Cluster { id: id, count: 1, first_seen_ns: 0, tokens: tokens, samples: [] }
  let entry = Entry { cluster: cluster, root: root, branch: branch, last_observation: id }
  Miner {
    branches: Map.put(miner.branches, root, Map.put(branches, branch, List.append(ids, id))),
    entries: Map.put(miner.entries, id, entry),
    observation: id
  }
end

pub fn cluster_branch(miner :: Miner, cluster :: Cluster) -> String do
  Map.get(miner.entries, cluster.id).branch
end

fn branches_at(miner :: Miner, root :: String) -> Map<String, List<Int>> do
  if Map.has_key(miner.branches, root) do
    Map.get(miner.branches, root)
  else
    Map.new()
  end
end

fn first_branch(tokens :: List<Token>) -> String do
  if List.length(tokens) == 0 do
    return "*"
  end
  let first = List.head(tokens)
  if first.kind != TokenKind.Literal || Regex.is_match(~r/[0-9]/, first.text) do
    "*"
  else
    "literal:" <> first.text
  end
end

fn same_token(left :: Token, right :: Token) -> Bool do
  left.kind == right.kind && left.text == right.text
end

fn similarity(template :: List<Token>,
  incoming :: List<Token>,
  at :: Int,
  matches :: Int,
  wildcards :: Int) -> (Int, Int) do
  if at == List.length(template) do
    return (matches, wildcards)
  end
  let left = List.get(template, at)
  let right = List.get(incoming, at)
  if left.kind == TokenKind.Wildcard do
    similarity(template, incoming, at + 1, matches, wildcards + 1)
  else if same_token(left, right) do
    similarity(template, incoming, at + 1, matches + 1, wildcards)
  else
    similarity(template, incoming, at + 1, matches, wildcards)
  end
end

fn best_match(miner :: Miner, ids :: List<Int>, tokens :: List<Token>) -> Option<Entry> do
  let (best_id, matches, _) = List.reduce(ids,
    (0, -1, -1),
    fn best, id do
      let (best_id, best_matches, best_wildcards) = best
      let entry = Map.get(miner.entries, id)
      let (matches, wildcards) = similarity(entry.cluster.tokens, tokens, 0, 0, 0)
      if matches > best_matches
        || matches == best_matches
          && (wildcards > best_wildcards || wildcards == best_wildcards && id < best_id) do
        (id, matches, wildcards)
      else
        best
      end
    end)
  # Drain's 0.4 threshold. Equal typed masks are evidence, while learned wildcards are not.
  if best_id != 0 && matches * 5 >= List.length(tokens) * 2 do
    Some(Map.get(miner.entries, best_id))
  else
    None
  end
end

fn generalize(template :: List<Token>, incoming :: List<Token>) -> List<Token> do
  for index in 0..List.length(template) do
    let previous = List.get(template, index)
    if same_token(previous, List.get(incoming, index)) || previous.kind == TokenKind.Wildcard do
      previous
    else
      Token { kind: TokenKind.Wildcard, text: "", space_before: previous.space_before }
    end
  end
end

fn add_sample(samples :: List<String>, body :: String) -> List<String> do
  if List.length(samples) >= 20 do
    samples
  else
    List.append(samples, String.slice(body, 0, 512))
  end
end

fn evict_oldest(miner :: Miner) -> Miner do
  if cluster_count(miner) < capacity() do
    return miner
  end
  let oldest = List.reduce(Map.to_list(miner.entries),
    miner.observation,
    fn best, pair do
      let (id, entry) = pair
      if best == miner.observation
        || entry.last_observation < (Map.get(miner.entries, best)).last_observation do
        id
      else
        best
      end
    end)
  let evicted = Map.get(miner.entries, oldest)
  let branches = branches_at(miner, evicted.root)
  let kept = List.filter(Map.get(branches, evicted.branch), fn id -> id != oldest end)
  let remaining = if List.length(kept) == 0 do
    Map.delete(branches, evicted.branch)
  else
    Map.put(branches, evicted.branch, kept)
  end
  let roots = if Map.size(remaining) == 0 do
    Map.delete(miner.branches, evicted.root)
  else
    Map.put(miner.branches, evicted.root, remaining)
  end
  Miner {
    branches: roots,
    entries: Map.delete(miner.entries, oldest),
    observation: miner.observation
  }
end

fn create_cluster(miner :: Miner,
  root :: String,
  preferred :: String,
  tokens :: List<Token>,
  body :: String,
  seen_ns :: Int) -> (Miner, Cluster) do
  let branches = branches_at(miner, root)
  # Reserve one of the 32 children for Drain's fallback route.
  let branch = if Map.has_key(branches, preferred) || Map.size(Map.delete(branches, "*")) < 31 do
    preferred
  else
    "*"
  end
  let ids = if Map.has_key(branches, branch) do
    Map.get(branches, branch)
  else
    []
  end
  let id = miner.observation
  let cluster = Cluster {
    id: id,
    count: 1,
    first_seen_ns: seen_ns,
    tokens: tokens,
    samples: add_sample([], body)
  }
  let entry = Entry { cluster: cluster, root: root, branch: branch, last_observation: id }
  let roots = Map.put(miner.branches, root, Map.put(branches, branch, List.append(ids, id)))
  (Miner { branches: roots, entries: Map.put(miner.entries, id, entry), observation: id }, cluster)
end

fn observe_tokens(miner :: Miner,
  scope :: String,
  body :: String,
  seen_ns :: Int,
  tokens :: List<Token>,
  retain_all :: Bool) -> (Miner, Cluster) do
  let root = "#{List.length(tokens)}:#{scope}"
  let branches = branches_at(miner, root)
  let preferred = first_branch(tokens)
  let branch = if Map.has_key(branches, preferred) do
    preferred
  else
    "*"
  end
  let ids = if Map.has_key(branches, branch) do
    Map.get(branches, branch)
  else
    []
  end
  case best_match(miner, ids, tokens) do
    None ->
      let retained = if retain_all do
        miner
      else
        evict_oldest(miner)
      end
      create_cluster(retained, root, preferred, tokens, body, seen_ns)
    Some(entry) ->
      let previous = entry.cluster
      let cluster = Cluster {
        id: previous.id,
        count: previous.count + 1,
        first_seen_ns: previous.first_seen_ns,
        tokens: generalize(previous.tokens, tokens),
        samples: add_sample(previous.samples, body)
      }
      let updated = Entry {
        cluster: cluster,
        root: entry.root,
        branch: entry.branch,
        last_observation: miner.observation
      }
      (Miner {
          branches: miner.branches,
          entries: Map.put(miner.entries, cluster.id, updated),
          observation: miner.observation
        },
        cluster)
  end
end

## The registry owns restored patterns and their lifetime. Keep them eligible for matching.
pub fn observe_restored(miner :: Miner,
  scope :: String,
  tokens :: List<Token>) -> (Miner, Cluster) do
  let next = Miner {
    branches: miner.branches,
    entries: miner.entries,
    observation: miner.observation + 1
  }
  observe_tokens(next, scope, "", 0, tokens, true)
end

# Scope lets a caller keep formatter envelopes separate within the same capacity.
# Pass scrubbed text and its arrival time. Oversized inputs are singletons with no retained state.
pub fn observe(miner :: Miner,
  scope :: String,
  body :: String,
  seen_ns :: Int) -> (Miner, Cluster) do
  let next = Miner {
    branches: miner.branches,
    entries: miner.entries,
    observation: miner.observation + 1
  }
  let masked = if Bytes.length(Bytes.from_utf8(scope)) <= 4096 do
    tokenize(body)
  else
    None
  end
  case masked do
    Some(tokens) -> observe_tokens(next, scope, body, seen_ns, tokens, false)
    None -> (next,
      Cluster {
        id: next.observation,
        count: 1,
        first_seen_ns: seen_ns,
        tokens: [Token { kind: TokenKind.Wildcard, text: "", space_before: false }],
        samples: []
      })
  end
end
