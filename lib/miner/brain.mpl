from Miner import Cluster, sample_prefix
from MinerTokens import Token, TokenKind, TokenSpan, max_body_bytes, tokenize_spanned

pub struct BrainObservation do
  line_id :: Int
  scope :: String
  body :: String
  seen_ns :: Int
end

pub struct BrainGroup do
  cluster :: Cluster
  line_ids :: List<Int>
  # In line_ids order. None denotes an untracked, rejected singleton.
  traces :: List<Option<List<TokenSpan>>>
end

pub struct BrainConfig do
  weight_percent :: Int
  branch_threshold :: Int
  mask :: Bool
end

struct Line do
  observation :: BrainObservation
  tokens :: List<Token>
  spans :: List<TokenSpan>
end

struct Root do
  frequency :: Int
  positions :: List<Int>
end

struct Column do
  position :: Int
  frequency :: Int
  branches :: Int
end

pub fn brain_window_elapsed(first_seen_ns :: Int, seen_ns :: Int) -> Bool do
  seen_ns >= 60000000000 && first_seen_ns <= seen_ns - 60000000000
end

fn larger(left :: Int, right :: Int) -> Int do
  if left > right do
    left
  else
    right
  end
end

# Scalar decisions shared by the grouping code and the D20 result laws.
fn prefer_root(frequency :: Int,
  size :: Int,
  peak :: Int,
  weight :: Int,
  best_frequency :: Int,
  best_size :: Int) -> Bool do
  frequency * 100 >= peak * weight
    && (size > best_size || size == best_size && frequency > best_frequency)
end

fn parent_literal(frequency :: Int, root_frequency :: Int, branches :: Int) -> Bool do
  frequency > root_frequency && branches == 1
end

fn child_literal(branches :: Int, threshold :: Int) -> Bool do
  branches > 0 && branches < threshold
end

fn column_order(a_branches :: Int,
  a_frequency :: Int,
  a_position :: Int,
  b_branches :: Int,
  b_frequency :: Int,
  b_position :: Int) -> Int do
  if a_branches != b_branches do
    a_branches - b_branches
  else if a_frequency != b_frequency do
    b_frequency - a_frequency
  else
    a_position - b_position
  end
end

fn word(token :: Token) -> String do
  if token.space_before do
    " " <> token.text
  else
    token.text
  end
end

fn frequency_at(counts :: Map<String, Int>, key :: String) -> Int do
  if Map.has_key(counts, key) do
    Map.get(counts, key)
  else
    0
  end
end

fn count_words(lines :: List<Line>, position :: Int) -> Map<String, Int> do
  List.reduce(lines,
    Map.new(),
    fn counts, line do
      let token = List.get(line.tokens, position)
      if token.kind == TokenKind.Literal do
        let key = word(token)
        Map.put(counts, key, frequency_at(counts, key) + 1)
      else
        counts
      end
    end)
end

# Brain §III-C groups equal-frequency words with their original positions.
fn select_root(line :: Line, counts :: List<Map<String, Int>>, weight :: Int) -> Root do
  let combinations = List.reduce(List.enumerate(line.tokens),
    Map.new(),
    fn groups, pair do
      let (position, token) = pair
      if token.kind == TokenKind.Literal do
        let frequency = frequency_at(List.get(counts, position), word(token))
        let positions = if Map.has_key(groups, frequency) do
          Map.get(groups, frequency)
        else
          []
        end
        Map.put(groups, frequency, List.append(positions, position))
      else
        groups
      end
    end)
  let buckets = Map.to_list(combinations)
  let peak = List.reduce(buckets, 0, fn highest, pair -> larger(highest, Tuple.first(pair)) end)
  List.reduce(buckets,
    Root { frequency: 0, positions: [] },
    fn best, pair do
      let (frequency, positions) = pair
      let size = List.length(positions)
      let best_size = List.length(best.positions)
      if prefer_root(frequency, size, peak, weight, best.frequency, best_size) do
        Root { frequency: frequency, positions: positions }
      else
        best
      end
    end)
end

fn root_key(line :: Line, root :: Root) -> String do
  let terms = for position in root.positions do
    "#{position}:" <> Json.encode_string(word(List.get(line.tokens, position)))
  end
  String.join(terms, ",")
end

fn add_line(groups :: Map<String, List<Line>>,
  key :: String,
  line :: Line) -> Map<String, List<Line>> do
  let members = if Map.has_key(groups, key) do
    Map.get(groups, key)
  else
    []
  end
  Map.put(groups, key, List.append(members, line))
end

fn variable(token :: Token) -> Token do
  Token { kind: TokenKind.Wildcard, text: "", space_before: token.space_before }
end

fn describe_column(lines :: List<Line>,
  counts :: List<Map<String, Int>>,
  position :: Int) -> Column do
  let frequencies = List.get(counts, position)
  let (values, peak, masked) = List.reduce(lines,
    (Set.new(), 0, false),
    fn stats, line do
      let (values, peak, masked) = stats
      let token = List.get(line.tokens, position)
      if token.kind == TokenKind.Literal do
        let key = word(token)
        let next = (Set.add(values, key), larger(peak, frequency_at(frequencies, key)), masked)
        next
      else
        (values, peak, true)
      end
    end)
  let branches = if masked do
    0
  else
    Set.size(values)
  end
  Column { position: position, frequency: peak, branches: branches }
end

fn finish_group(lines :: List<Line>, literals :: Set<Int>) -> BrainGroup do
  let first = List.head(lines)
  let template = for pair in List.enumerate(first.tokens) do
    let (position, token) = pair
    if Set.contains(literals, position) do
      token
    else
      variable(token)
    end
  end
  let samples = for line in List.take(lines, 20) do
    sample_prefix(line.observation.body)
  end
  BrainGroup {
    cluster: Cluster {
      id: first.observation.line_id + 1,
      count: List.length(lines),
      first_seen_ns: first.observation.seen_ns,
      tokens: template,
      samples: samples
    },
    line_ids: List.map(lines, fn line -> line.observation.line_id end),
    traces: List.map(lines, fn line -> Some(line.spans) end)
  }
end

fn child_order(a :: Column, b :: Column) -> Int do
  column_order(a.branches, a.frequency, a.position, b.branches, b.frequency, b.position)
end

# Brain §III-E. A constant with several values forks the group. Recompute the
# remaining column cardinalities on each fork before choosing the next child.
fn child_groups(lines :: List<Line>,
  counts :: List<Map<String, Int>>,
  columns :: List<Column>,
  literals :: Set<Int>,
  threshold :: Int) -> List<BrainGroup> do
  case columns do
    [] -> [finish_group(lines, literals)]
    column :: rest ->
      if !child_literal(column.branches, threshold) do
        return child_groups(lines, counts, rest, literals, threshold)
      end
      let kept = Set.add(literals, column.position)
      if column.branches == 1 do
        return child_groups(lines, counts, rest, kept, threshold)
      end
      let branches = List.reduce(lines,
        Map.new(),
        fn groups, line do add_line(groups, word(List.get(line.tokens, column.position)), line) end)
      List.flat_map(Map.to_list(branches),
        fn pair do
          let members = Tuple.second(pair)
          let remaining = List.map(rest,
            fn item -> describe_column(members, counts, item.position) end)
          child_groups(members,
            counts,
            List.sort(remaining, fn left, right -> child_order(left, right) end),
            kept,
            threshold)
        end)
  end
end

fn complete_root(lines :: List<Line>,
  counts :: List<Map<String, Int>>,
  config :: BrainConfig) -> List<BrainGroup> do
  let root = select_root(List.head(lines), counts, config.weight_percent)
  let root_positions = Set.from_list(root.positions)
  let columns = for position in 0..List.length(counts) when !Set.contains(root_positions,
    position) do
    describe_column(lines, counts, position)
  end
  # Brain §III-D. Higher-frequency columns contribute a parent literal only
  # when the whole initial group agrees on the word.
  let parents = List.filter(columns,
    fn column -> parent_literal(column.frequency, root.frequency, column.branches) end)
  let literals = List.reduce(parents,
    root_positions,
    fn kept, column -> Set.add(kept, column.position) end)
  let children = List.filter(columns, fn column -> column.frequency <= root.frequency end)
  child_groups(lines,
    counts,
    List.sort(children, fn left, right -> child_order(left, right) end),
    literals,
    config.branch_threshold)
end

fn mine_partition(lines :: List<Line>, config :: BrainConfig) -> List<BrainGroup> do
  let counts = for position in 0..List.length(List.head(lines).tokens) do
    count_words(lines, position)
  end
  let initial_groups = List.reduce(lines,
    Map.new(),
    fn groups, line do
      let root = select_root(line, counts, config.weight_percent)
      add_line(groups, root_key(line, root), line)
    end)
  List.flat_map(Map.to_list(initial_groups),
    fn pair -> complete_root(Tuple.second(pair), counts, config) end)
end

# The caller supplies a project's completed arrival window in arrival order,
# with distinct nonnegative replay-wide line IDs (each < Int.max).
# Config weight is in 0..100 and threshold >= 2. Groups use the same Cluster
# as Drain and expose the byte spans from the SAME lexer scan used to mine.
pub fn mine_brain_window(observations :: List<BrainObservation>,
  config :: BrainConfig) -> List<BrainGroup> do
  let (partitions, singletons) = List.reduce(observations,
    (Map.new(), []),
    fn state, observation do
      let (partitions, singletons) = state
      let trace = if Bytes.length(Bytes.from_utf8(observation.scope)) <= max_body_bytes() do
        tokenize_spanned(observation.body, config.mask)
      else
        None
      end
      case trace do
        Some(items) ->
          let tokens = List.map(items, fn item -> item.token end)
          let line = Line { observation: observation, tokens: tokens, spans: items }
          let partition = "#{List.length(tokens)}:" <> observation.scope
          let next = (add_line(partitions, partition, line), singletons)
          next
        None ->
          let cluster = Cluster {
            id: observation.line_id + 1,
            count: 1,
            first_seen_ns: observation.seen_ns,
            tokens: [Token { kind: TokenKind.Wildcard, text: "", space_before: false }],
            samples: []
          }
          let group = BrainGroup { cluster: cluster, line_ids: [observation.line_id], traces: [None] }
          let next = (partitions, List.append(singletons, group))
          next
      end
    end)
  List.flat_map(Map.to_list(partitions), fn pair -> mine_partition(Tuple.second(pair), config) end)
    ++ singletons
end
