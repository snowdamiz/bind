from DriftSites import IndexedCallSite, literals
from MinerTokens import max_body_bytes, tokenize_with_masking

pub struct TokenCorpus do
  documents :: Int
  frequency :: Map<String, Int>
end

pub struct WeightedToken do
  text :: String
  weight :: Float
end

pub struct LiteralTokens do
  tokens :: List<WeightedToken>
  total :: Float
end

fn token_texts(site :: IndexedCallSite) -> List<String>!String do
  let parts = literals(site)
  let bytes = List.reduce(parts, 0, fn size, part -> size + Bytes.length(Bytes.from_utf8(part)) end)
  if bytes > max_body_bytes() do
    return Err("indexed skeleton exceeds the loader tokenizer byte limit")
  end
  let pieces = for part in parts do
    case tokenize_with_masking(part, false) do
      Some(tokens) -> List.map(tokens, fn token -> token.text end)
      None -> return Err("indexed skeleton exceeds the loader tokenizer token limit")
    end
  end
  let tokens = List.flatten(pieces)
  if List.length(tokens) > 128 do
    Err("indexed skeleton exceeds the loader tokenizer token limit")
  else
    Ok(tokens)
  end
end

# Supply the base service's call sites when document frequencies are available.
pub fn token_corpus(sites :: List<IndexedCallSite>) -> TokenCorpus do
  let (documents, frequency) = List.reduce(sites,
    (0, Map.new()),
    fn((count, counts), site) do
      case token_texts(site) do
        Err(_) -> (count, counts)
        Ok(tokens) ->
          let unique = Set.to_list(Set.from_list(tokens))
          let updated = List.reduce(unique,
            counts,
            fn(acc, token) do
              let previous = if Map.has_key(acc, token) do
                Map.get(acc, token)
              else
                0
              end
              Map.put(acc, token, previous + 1)
            end)
          let result = (count + 1, updated)
          result
      end
    end)
  TokenCorpus { documents: documents, frequency: frequency }
end

fn ln(value :: Float) -> Float do
  if value > 1.5 do
    return 0.6931471805599453 + ln(value / 2.0)
  end
  let ratio = (value - 1.0) / (value + 1.0)
  let square = ratio * ratio
  let (_, sum) = List.reduce(Range.to_list(0..12),
    (ratio, 0.0),
    fn((term, sum), n) -> (term * square, sum + term / Int.to_float(2 * n + 1)) end)
  2.0 * sum
end

fn token_weight(corpus :: Option<TokenCorpus>, token :: String) -> Float do
  case corpus do
    Some(stats) when stats.documents > 0 ->
      # A new head token gets the same weight as a singleton in the base.
      let frequency = if Map.has_key(stats.frequency, token) do
        Map.get(stats.frequency, token)
      else
        1
      end
      ln(1.0 + Int.to_float(stats.documents) / Int.to_float(frequency))
    _ -> 1.0
  end
end

pub fn weighted_tokens(site :: IndexedCallSite,
  corpus :: Option<TokenCorpus>) -> LiteralTokens!String do
  let tokens = for text in token_texts(site)? do
    WeightedToken { text: text, weight: token_weight(corpus, text) }
  end
  let total = List.reduce(tokens, 0.0, fn sum, token -> sum + token.weight end)
  Ok(LiteralTokens { tokens: tokens, total: total })
end

fn row(previous :: List<Float>,
  left :: WeightedToken,
  right :: List<WeightedToken>) -> List<Float> do
  List.reduce(List.enumerate(right),
    [0.0],
    fn(current, (column, token)) do
      let best = Math.max(List.last(current), List.get(previous, column + 1))
      let matched = if left.text == token.text do
        Math.max(best, List.get(previous, column) + left.weight)
      else
        best
      end
      List.append(current, matched)
    end)
end

pub fn similarity(base :: LiteralTokens, head :: LiteralTokens) -> Float do
  let total = base.total + head.total
  if base.total == 0.0 || head.total == 0.0 do
    return 0.0
  end
  let initial = for _ in 0..(List.length(head.tokens) + 1) do
    0.0
  end
  let matched = List.last(List.reduce(base.tokens,
    initial,
    fn previous, token -> row(previous, token, head.tokens) end))
  # With the same literal weights on both sides, the section 4 F-score
  # simplifies to twice the common weight divided by the total weight.
  2.0 * matched / total
end
