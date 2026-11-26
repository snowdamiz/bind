from MinerMatch import Fit, apply_fit, fit
from MinerTokens import Token, TokenKind, render, tokenize_with_masking

pub struct Cluster do
  id :: Int
  count :: Int
  first_seen_ns :: Int
  tokens :: List<Token>
  samples :: List<String>
end

struct Entry do
  cluster :: Cluster
  routes :: List<String>
  last_observation :: Int
end

pub struct Miner do
  branches :: Map<String, List<Int>>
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

pub fn first_route(tokens :: List<Token>) -> String do
  if List.length(tokens) == 0 do
    return "empty"
  end
  let first = List.head(tokens)
  case first.kind do
    Literal -> "literal:" <> first.text
    Identifier -> "identifier:" <> first.text
    _ -> "masked"
  end
end

fn stable(token :: Token) -> Bool do
  token.kind != TokenKind.Span && token.kind != TokenKind.Wildcard
end

fn routes_for(scope :: String, tokens :: List<Token>) -> List<String> do
  let prefix = "#{Bytes.length(Bytes.from_utf8(scope))}:#{scope}:"
  let first = prefix <> "head:" <> first_route(tokens)
  let length = List.length(tokens)
  if length < 2 do
    return [first]
  end
  let penultimate = List.get(tokens, length - 2)
  let last = List.last(tokens)
  if stable(penultimate) && stable(last) do
    [first, prefix <> "tail:" <> render([penultimate, last])]
  else
    [first]
  end
end

fn branch_at(branches :: Map<String, List<Int>>, route :: String) -> List<Int> do
  if Map.has_key(branches, route) do
    Map.get(branches, route)
  else
    []
  end
end

fn candidates(miner :: Miner, routes :: List<String>) -> List<Int> do
  let first = List.head(routes)
  let head = branch_at(miner.branches, first)
  if List.length(routes) == 1 do
    return head
  end
  let tail = List.filter(branch_at(miner.branches, List.last(routes)),
    fn id -> List.head((Map.get(miner.entries, id)).routes) != first end)
  head ++ tail
end

fn prefer(candidate :: Fit, id :: Int, best :: Fit, best_id :: Int) -> Bool do
  candidate.matches > best.matches
    || candidate.matches == best.matches
      && (candidate.wildcards > best.wildcards
        || candidate.wildcards == best.wildcards && id < best_id)
end

fn best_match(miner :: Miner,
  routes :: List<String>,
  tokens :: List<Token>) -> Option<(Entry, Fit)> do
  let first = List.head(routes)
  let ids = candidates(miner, routes)
  List.reduce(ids,
    None,
    fn best, id do
      let entry = Map.get(miner.entries, id)
      let template = entry.cluster.tokens
      case fit(template, tokens, List.head(entry.routes) == first) do
        None -> best
        Some(candidate) ->
          case best do
            None -> Some((entry, candidate))
            Some((other, previous)) ->
              if prefer(candidate, id, previous, other.cluster.id) do
                Some((entry, candidate))
              else
                best
              end
          end
      end
    end)
end

fn remove_routes(branches :: Map<String, List<Int>>,
  routes :: List<String>,
  id :: Int) -> Map<String, List<Int>> do
  List.reduce(routes,
    branches,
    fn current, route do
      let kept = List.filter(Map.get(current, route), fn candidate -> candidate != id end)
      if List.length(kept) == 0 do
        Map.delete(current, route)
      else
        Map.put(current, route, kept)
      end
    end)
end

fn add_routes(branches :: Map<String, List<Int>>,
  routes :: List<String>,
  id :: Int) -> Map<String, List<Int>> do
  List.reduce(routes,
    branches,
    fn current, route do Map.put(current, route, List.append(branch_at(current, route), id)) end)
end

## Restore candidates in creation order so tied scores keep the oldest cluster.
pub fn restore_cluster(miner :: Miner, scope :: String, tokens :: List<Token>) -> Miner do
  let id = miner.observation + 1
  let routes = routes_for(scope, tokens)
  let cluster = Cluster { id: id, count: 1, first_seen_ns: 0, tokens: tokens, samples: [] }
  let entry = Entry { cluster: cluster, routes: routes, last_observation: id }
  Miner {
    branches: add_routes(miner.branches, routes, id),
    entries: Map.put(miner.entries, id, entry),
    observation: id
  }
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
  Miner {
    branches: remove_routes(miner.branches, evicted.routes, oldest),
    entries: Map.delete(miner.entries, oldest),
    observation: miner.observation
  }
end

fn create_cluster(miner :: Miner,
  routes :: List<String>,
  tokens :: List<Token>,
  body :: String,
  seen_ns :: Int) -> (Miner, Cluster) do
  let id = miner.observation
  let cluster = Cluster {
    id: id,
    count: 1,
    first_seen_ns: seen_ns,
    tokens: tokens,
    samples: add_sample([], body)
  }
  let entry = Entry { cluster: cluster, routes: routes, last_observation: id }
  (Miner {
      branches: add_routes(miner.branches, routes, id),
      entries: Map.put(miner.entries, id, entry),
      observation: id
    },
    cluster)
end

fn observe_tokens(miner :: Miner,
  scope :: String,
  body :: String,
  seen_ns :: Int,
  tokens :: List<Token>,
  retain_all :: Bool) -> (Miner, Cluster) do
  let routes = routes_for(scope, tokens)
  case best_match(miner, routes, tokens) do
    None ->
      let retained = if retain_all do
        miner
      else
        evict_oldest(miner)
      end
      create_cluster(retained, routes, tokens, body, seen_ns)
    Some((entry, candidate)) ->
      let previous = entry.cluster
      let cluster = Cluster {
        id: previous.id,
        count: previous.count + 1,
        first_seen_ns: previous.first_seen_ns,
        tokens: apply_fit(previous.tokens, tokens, candidate),
        samples: add_sample(previous.samples, body)
      }
      let updated_routes = routes_for(scope, cluster.tokens)
      let branches = if updated_routes == entry.routes do
        miner.branches
      else
        add_routes(remove_routes(miner.branches, entry.routes, cluster.id),
          updated_routes,
          cluster.id)
      end
      let updated = Entry {
        cluster: cluster,
        routes: updated_routes,
        last_observation: miner.observation
      }
      (Miner {
          branches: branches,
          entries: Map.put(miner.entries, cluster.id, updated),
          observation: miner.observation
        },
        cluster)
  end
end

## The registry owns the durable candidates and their retention.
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
  observe_with_masking(miner, scope, body, seen_ns, true)
end

pub fn observe_with_masking(miner :: Miner,
  scope :: String,
  body :: String,
  seen_ns :: Int,
  mask :: Bool) -> (Miner, Cluster) do
  let next = Miner {
    branches: miner.branches,
    entries: miner.entries,
    observation: miner.observation + 1
  }
  let masked = if Bytes.length(Bytes.from_utf8(scope)) <= 4096 do
    tokenize_with_masking(body, mask)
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
