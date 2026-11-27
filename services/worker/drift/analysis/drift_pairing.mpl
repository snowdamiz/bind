from DriftSites import IndexedCallSite, literals
from DriftSimilarity import TokenCorpus, LiteralTokens, weighted_tokens, similarity

pub type MappedFile do
  Modified(String)
  Renamed(String, String)
  Added(String)
  Removed(String)
end

pub type PairReason do
  EqualSkeleton
  TokenSimilarity(Float)
  RetainedExpression
end

pub type SitePair do
  Paired(IndexedCallSite, IndexedCallSite, PairReason)
  OnlyBase(IndexedCallSite)
  OnlyHead(IndexedCallSite)
end

pub struct FilePairs do
  base_path :: Option<String>
  head_path :: Option<String>
  sites :: List<SitePair>
end

struct Candidate do
  base :: IndexedCallSite
  head :: IndexedCallSite
  rank :: Int
  score :: Float
  reason :: PairReason
end

struct Matches do
  taken_base :: Set<U64>
  taken_head :: Set<U64>
  paired :: List<SitePair>
end

struct TokenizedSite do
  site :: IndexedCallSite
  tokens :: LiteralTokens
end

type ExactPass do
  SameHolesAndLevel
  SameHoles
  SameExpressions
  SameSymbol
  SameHash
end

type ExactKey = (U64, String, List<(String, Option<String>)>, Option<Int>)

fn source_order(a :: IndexedCallSite, b :: IndexedCallSite) -> Int do
  if a.line != b.line do
    return a.line - b.line
  end
  if a.column != b.column do
    return a.column - b.column
  end
  if a.end_line != b.end_line do
    return a.end_line - b.end_line
  end
  U64.compare(a.site_id, b.site_id)
end

fn candidate_order(a :: Candidate, b :: Candidate) -> Int do
  if a.rank != b.rank do
    return b.rank - a.rank
  end
  if a.score > b.score do
    return -1
  end
  if a.score < b.score do
    return 1
  end
  let base_order = source_order(a.base, b.base)
  if base_order != 0 do
    base_order
  else
    source_order(a.head, b.head)
  end
end

fn take_match(matches :: Matches,
  base :: IndexedCallSite,
  head :: IndexedCallSite,
  reason :: PairReason) -> Matches do
  Matches {
    taken_base: Set.add(matches.taken_base, base.site_id),
    taken_head: Set.add(matches.taken_head, head.site_id),
    paired: [Paired(base, head, reason)] ++ matches.paired
  }
end

fn take_candidates(candidates :: List<Candidate>, initial :: Matches) -> Matches do
  List.reduce(List.sort(candidates, candidate_order),
    initial,
    fn(matches, candidate) do
      let base = candidate.base
      let head = candidate.head
      if Set.contains(matches.taken_base, base.site_id)
        || Set.contains(matches.taken_head, head.site_id) do
        matches
      else
        take_match(matches, base, head, candidate.reason)
      end
    end)
end

fn exact_key(site :: IndexedCallSite, pass :: ExactPass) -> ExactKey do
  let holes = List.sort(site.holes, fn a, b -> a.n - b.n end)
  let signature = List.map(holes, fn hole -> (hole.expr, hole.type_hint) end)
  case pass do
    SameHolesAndLevel -> (site.skeleton_hash, site.symbol, signature, site.level)
    SameHoles -> (site.skeleton_hash, site.symbol, signature, None)
    SameExpressions ->
      let expressions = List.map(holes, fn hole -> (hole.expr, None) end)
      (site.skeleton_hash, site.symbol, expressions, None)
    SameSymbol -> (site.skeleton_hash, site.symbol, [], None)
    SameHash -> (site.skeleton_hash, "", [], None)
  end
end

fn take_exact(base :: List<IndexedCallSite>,
  head :: List<IndexedCallSite>,
  pass :: ExactPass,
  initial :: Matches) -> Matches do
  let available = List.filter(head, fn site -> !Set.contains(initial.taken_head, site.site_id) end)
  let buckets = List.reduce(available,
    Map.new(),
    fn(acc, site) do
      let key = exact_key(site, pass)
      let group = if Map.has_key(acc, key) do
        Map.get(acc, key)
      else
        Queue.new()
      end
      Map.put(acc, key, Queue.push(group, site))
    end)
  let (_, matches) = List.reduce(base,
    (buckets, initial),
    fn((groups, matches), site) do
      let key = exact_key(site, pass)
      if Set.contains(matches.taken_base, site.site_id) || !Map.has_key(groups, key) do
        (groups, matches)
      else
        let (right, rest) = Queue.pop(Map.get(groups, key))
        let next = if Queue.is_empty(rest) do
          Map.delete(groups, key)
        else
          Map.put(groups, key, rest)
        end
        let matched = take_match(matches, site, right, EqualSkeleton)
        let result = (next, matched)
        result
      end
    end)
  matches
end

fn retained_expression(base :: IndexedCallSite, head :: IndexedCallSite) -> Bool do
  case head.holes do
    [hole] ->
      String.trim(hole.expr) != ""
        && List.length(literals(head)) == 0
        && List.length(literals(base)) > 0
        && List.any(base.holes, fn before -> before.expr == hole.expr end)
    _ -> false
  end
end

fn fuzzy_candidates(base :: List<IndexedCallSite>,
  head :: List<IndexedCallSite>,
  corpus :: Option<TokenCorpus>) -> List<Candidate>!String do
  let symbols = Set.from_list(List.map(base, fn site -> site.symbol end))
  let profiles = for site in head when site.symbol != "" && Set.contains(symbols, site.symbol) do
    TokenizedSite { site: site, tokens: weighted_tokens(site, corpus)? }
  end
  let buckets = List.reduce(profiles,
    Map.new(),
    fn(acc, profile) do
      let symbol = profile.site.symbol
      let group = if Map.has_key(acc, symbol) do
        Map.get(acc, symbol)
      else
        []
      end
      Map.put(acc, symbol, [profile] ++ group)
    end)
  let candidates = for left in base when left.symbol != "" && Map.has_key(buckets, left.symbol) do
    let tokens = weighted_tokens(left, corpus)?
    let scored = for right in Map.get(buckets, left.symbol) do
      let score = similarity(tokens, right.tokens)
      if score > 0.5 do
        Some(Candidate {
          base: left,
          head: right.site,
          rank: 1,
          score: score,
          reason: TokenSimilarity(score)
        })
      else if retained_expression(left, right.site) do
        # A literal-free head has no LCS score. Require an unchanged hole
        # expression and give ordinary literal matches precedence.
        Some(Candidate {
          base: left,
          head: right.site,
          rank: 0,
          score: 1.0,
          reason: RetainedExpression
        })
      else
        None
      end
    end
    List.flat_map(scored,
      fn value -> case value do
        Some(candidate) -> [candidate]
        None -> []
      end end)
  end
  Ok(List.flatten(candidates))
end

fn sites_at(files :: Map<String, List<IndexedCallSite>>,
  path :: Option<String>) -> List<IndexedCallSite>!String do
  case path do
    Some(name) when Map.has_key(files, name) -> Ok(List.sort(Map.get(files, name), source_order))
    Some(_) -> Err("mapped file snapshot is missing")
    None -> Ok([])
  end
end

# Renamed takes the GitHub previous_filename followed by filename.
pub fn pair_file(file :: MappedFile,
  base_files :: Map<String, List<IndexedCallSite>>,
  head_files :: Map<String, List<IndexedCallSite>>,
  corpus :: Option<TokenCorpus>) -> FilePairs!String do
  let (base_path, head_path) = case file do
    Modified(path) -> (Some(path), Some(path))
    Renamed(previous_filename, filename) -> (Some(previous_filename), Some(filename))
    Added(path) -> (None, Some(path))
    Removed(path) -> (Some(path), None)
  end
  let base = sites_at(base_files, base_path)?
  let head = sites_at(head_files, head_path)?
  let initial = Matches { taken_base: Set.new(), taken_head: Set.new(), paired: [] }
  let exact = List.reduce([SameHolesAndLevel, SameHoles, SameExpressions, SameSymbol, SameHash],
    initial,
    fn matches, pass -> take_exact(base, head, pass, matches) end)
  let remaining_base = List.filter(base,
    fn site -> !Set.contains(exact.taken_base, site.site_id) end)
  let remaining_head = List.filter(head,
    fn site -> !Set.contains(exact.taken_head, site.site_id) end)
  let candidates = fuzzy_candidates(remaining_base, remaining_head, corpus)?
  let all = take_candidates(candidates, exact)
  let removed = for site in remaining_base when !Set.contains(all.taken_base, site.site_id) do
    OnlyBase(site)
  end
  let added = for site in remaining_head when !Set.contains(all.taken_head, site.site_id) do
    OnlyHead(site)
  end
  Ok(FilePairs {
    base_path: base_path,
    head_path: head_path,
    sites: List.reverse(all.paired) ++ removed ++ added
  })
end
