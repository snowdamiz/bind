from MinerTokens import Token, TokenKind

pub type Change do
  Keep
  Slots
  SpanBetween(Int, Int)
end

pub struct Fit do
  matches :: Int
  wildcards :: Int
  change :: Change
end

struct Edge do
  width :: Int
  matches :: Int
  words :: Int
end

pub fn same_token(left :: Token, right :: Token) -> Bool do
  left.kind == right.kind && left.text == right.text && left.space_before == right.space_before
end

fn delimiter(token :: Token) -> Bool do
  token.kind == TokenKind.Literal && (token.text == "=" || token.text == ":" || token.text == ",")
end

fn assignment_at(tokens :: List<Token>, index :: Int) -> Bool do
  index >= 0
    && index < List.length(tokens)
    && (List.get(tokens, index)).kind == TokenKind.Literal
    && (List.get(tokens, index)).text == "="
    && !(List.get(tokens, index)).space_before
end

fn slots(template :: List<Token>,
  incoming :: List<Token>,
  at :: Int,
  width :: Int,
  matches :: Int,
  wildcards :: Int) -> Option<Fit> do
  if at == width do
    if matches + wildcards == width do
      return Some(Fit { matches: matches, wildcards: wildcards, change: Keep })
    end
    if matches * 5 >= width * 2 do
      return Some(Fit { matches: matches, wildcards: wildcards, change: Slots })
    end
    return None
  end
  let left = List.get(template, at)
  let right = List.get(incoming, at)
  if left.kind == TokenKind.Span do
    return None
  end
  if same_token(left, right) do
    return slots(template, incoming, at + 1, width, matches + 1, wildcards)
  end
  if delimiter(left)
    || delimiter(right)
    || assignment_at(template, at + 1)
    || assignment_at(incoming, at + 1) do
    return None
  end
  if left.kind == TokenKind.Wildcard && left.space_before == right.space_before do
    slots(template, incoming, at + 1, width, matches, wildcards + 1)
  else
    slots(template, incoming, at + 1, width, matches, wildcards)
  end
end

fn before_shared_colon(template :: List<Token>,
  incoming :: List<Token>,
  left_at :: Int,
  right_at :: Int,
  left :: Token,
  right :: Token) -> Bool do
  if left.space_before != right.space_before
    || left_at + 1 >= List.length(template)
    || right_at + 1 >= List.length(incoming) do
    return false
  end
  let colon = List.get(template, left_at + 1)
  colon.kind == TokenKind.Literal
    && colon.text == ":"
    && same_token(colon, List.get(incoming, right_at + 1))
    && (left.kind == TokenKind.Wildcard && right.kind == TokenKind.Literal
      || left.kind == TokenKind.Identifier && right.kind == TokenKind.Literal
      || right.kind == TokenKind.Identifier
        && (left.kind == TokenKind.Literal || left.kind == TokenKind.Wildcard))
    && !delimiter(left)
    && !delimiter(right)
end

fn shared_edge(template :: List<Token>,
  incoming :: List<Token>,
  left_at :: Int,
  right_at :: Int,
  step :: Int,
  limit :: Int,
  edge :: Edge) -> Edge do
  if edge.width == limit do
    return edge
  end
  let left = List.get(template, left_at)
  let right = List.get(incoming, right_at)
  let equal = same_token(left, right)
  let soft = !equal
    && step == 1
    && before_shared_colon(template, incoming, left_at, right_at, left, right)
  if !equal && !soft do
    return edge
  end
  let evidence = if equal && !delimiter(left) do
    1
  else
    0
  end
  let word = if evidence == 1 && left.kind == TokenKind.Literal do
    1
  else
    0
  end
  shared_edge(template,
    incoming,
    left_at + step,
    right_at + step,
    step,
    limit,
    Edge { width: edge.width + 1, matches: edge.matches + evidence, words: edge.words + word })
end

fn has_assignment(tokens :: List<Token>, start :: Int, stop :: Int) -> Bool do
  if start == stop do
    false
  else
    assignment_at(tokens, start) || has_assignment(tokens, start + 1, stop)
  end
end

fn terminal_prefix(template :: List<Token>, incoming :: List<Token>, prefix :: Edge) -> Edge do
  if prefix.width == 0 do
    return prefix
  end
  let last = List.get(template, prefix.width - 1)
  if last.kind == TokenKind.Literal && (last.text == ":" || last.text == "=") do
    return prefix
  end
  let evidence = if !delimiter(last) && same_token(last, List.get(incoming, prefix.width - 1)) do
    1
  else
    0
  end
  let word = if evidence == 1 && last.kind == TokenKind.Literal do
    1
  else
    0
  end
  terminal_prefix(template,
    incoming,
    Edge {
      width: prefix.width - 1,
      matches: prefix.matches - evidence,
      words: prefix.words - word
    })
end

fn free_text(token :: Token) -> Bool do
  token.kind == TokenKind.Literal
    || token.kind == TokenKind.Wildcard
    || token.kind == TokenKind.Span
end

fn fits_span(template :: List<Token>,
  incoming :: List<Token>,
  left_width :: Int,
  right_width :: Int) -> Option<Fit> do
  let shared_width = if left_width < right_width do
    left_width
  else
    right_width
  end
  if shared_width < 2 do
    return None
  end
  let empty = Edge { width: 0, matches: 0, words: 0 }
  # Leave at least one token on either side for the value being replaced.
  let head = shared_edge(template, incoming, 0, 0, 1, shared_width - 1, empty)
  let tail = shared_edge(template,
    incoming,
    left_width - 1,
    right_width - 1,
    -1,
    shared_width - head.width - 1,
    empty)
  let head = if tail.width == 0 do
    terminal_prefix(template, incoming, head)
  else
    head
  end
  let left_stop = left_width - tail.width
  let right_stop = right_width - tail.width
  let left_gap = left_stop - head.width
  let right_gap = right_stop - head.width
  let matches = head.matches + tail.matches
  let words = head.words + tail.words
  # An explicit terminal delimiter plus two matching words identifies a
  # variable-width suffix even for a short label. Elsewhere retain the
  # three-anchor floor; an ordinary short common prefix is not sufficient.
  let min_matches = if tail.width == 0 && head.width > 0 do
    2
  else
    3
  end
  if matches < min_matches
    || words < 2
    || (head.width == 0 && (left_gap != 1 || right_gap != 1 || words < 3)) do
    return None
  end
  if tail.width > 0 && !(List.get(incoming, right_stop)).space_before do
    return None
  end
  let left_key = has_assignment(template, head.width, left_stop)
  let right_key = has_assignment(incoming, head.width, right_stop)
  # A field-looking fragment in free text may precede a shared field. Two
  # different assignments, or an extra field at end of line, stay separate.
  if (left_key || right_key)
    && (left_key && right_key || !assignment_at(incoming, right_stop + 1)) do
    return None
  end
  let left_value = List.get(template, head.width)
  let right_value = List.get(incoming, head.width)
  if left_value.space_before != right_value.space_before
    || tail.width == 0 && !(free_text(left_value) && free_text(right_value)) do
    return None
  end
  Some(Fit { matches: matches, wildcards: 1, change: SpanBetween(head.width, tail.width) })
end

pub fn fit(template :: List<Token>, incoming :: List<Token>, same_first :: Bool) -> Option<Fit> do
  let left_width = List.length(template)
  let right_width = List.length(incoming)
  let fixed = if same_first && left_width == right_width do
    slots(template, incoming, 0, left_width, 0, 0)
  else
    None
  end
  case fixed do
    Some(candidate) ->
      case candidate.change do
        Keep -> return fixed
        _ -> ()
      end
    None -> ()
  end
  case fits_span(template, incoming, left_width, right_width) do
    Some(candidate)
    None -> fixed
  end
end

fn hole(kind :: TokenKind, token :: Token) -> Token do
  Token { kind: kind, text: "", space_before: token.space_before }
end

fn generalize_slots(template :: List<Token>,
  incoming :: List<Token>,
  width :: Int) -> List<Token> do
  for index in 0..width do
    let previous = List.get(template, index)
    if same_token(previous, List.get(incoming, index)) || previous.kind == TokenKind.Wildcard do
      previous
    else
      hole(TokenKind.Wildcard, previous)
    end
  end
end

pub fn apply_fit(template :: List<Token>, incoming :: List<Token>, fit :: Fit) -> List<Token> do
  case fit.change do
    Keep -> template
    Slots -> generalize_slots(template, incoming, List.length(template))
    SpanBetween(head, tail) ->
      generalize_slots(template, incoming, head)
        ++ [hole(TokenKind.Span, List.get(template, head))]
        ++ List.drop(template, List.length(template) - tail)
  end
end
