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

fn word(token :: Token) -> Bool do
  token.kind == TokenKind.Literal && !delimiter(token)
end

fn known_value(token :: Token) -> Bool do
  token.kind != TokenKind.Literal && token.kind != TokenKind.Span
end

fn typed_value(token :: Token) -> Bool do
  known_value(token) && token.kind != TokenKind.Wildcard
end

fn protected_separator(tokens :: List<Token>, at :: Int) -> Bool do
  at > 0
    && at + 1 < List.length(tokens)
    && word(List.get(tokens, at))
    && known_value(List.get(tokens, at - 1))
    && known_value(List.get(tokens, at + 1))
end

# A lone final literal disagreement needs its own delimiter, or stronger
# structural context than a single common label and a recognized value.
pub fn terminal_slot_evidence(literal_anchors :: Int,
  established_value :: Bool,
  delimiter_before :: Bool) -> Bool do
  delimiter_before || (literal_anchors >= 2 && established_value)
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
  # A literal between two already recognized values is a separator, not
  # another untyped value. An otherwise compatible message with just one
  # newly disagreeing terminal word needs an explicit delimiter or
  # independent literal and lexical value evidence elsewhere.
  if word(left) && word(right) do
    if protected_separator(template, at) do
      return None
    end
    if at > 0 && at == width - 1 && matches + wildcards == at do
      let anchors = List.length(List.filter(template, fn item -> word(item) end)) - 1
      let values = List.filter(template, fn item -> known_value(item) end)
      if !terminal_slot_evidence(anchors,
        List.length(values) > 0,
        delimiter(List.get(template, at - 1))) do
        return None
      end
    end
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

# Extra wildcard slots need anchors independent of the variable-width gap.
# Before a terminal label, the slot must have a word on both sides.
# After an internal gap, require a leading word and two trailing words.
pub fn extra_slot_evidence(prefix_words :: Int,
  suffix_words :: Int,
  terminal_label :: Bool) -> Bool do
  prefix_words >= 1
    && suffix_words >= (if terminal_label do
        1
      else
        2
      end)
end

pub fn headless_anchor_floor(established_value :: Bool, incoming_class :: Bool) -> Int do
  if established_value && incoming_class do
    2
  else
    3
  end
end

fn fixed_value(left :: Token, right :: Token) -> Bool do
  left.space_before == right.space_before
    && left.space_before
    && left.kind != TokenKind.Span
    && right.kind != TokenKind.Span
    && free_text(left)
    && free_text(right)
    && !delimiter(left)
    && !delimiter(right)
end

# Once a span exists, its aligned prefix and suffix are authoritative.
# A new fit cannot shift the old span across a retained anchor or introduce
# a second span. Similarly, a fixed wildcard cannot swallow a new adjacent
# literal merely because it disagrees before a common suffix.
fn preserves_gap(template :: List<Token>, start :: Int, stop :: Int, terminal :: Bool) -> Bool do
  let spans = List.filter(template, fn item -> item.kind == TokenKind.Span end)
  if List.length(spans) != 0 do
    return List.length(spans) == 1
      && stop == start + 1
      && (List.get(template, start)).kind == TokenKind.Span
  end
  if terminal do
    return true
  end
  let gap = List.take(List.drop(template, start), stop - start)
  let slots = List.filter(gap, fn item -> item.kind == TokenKind.Wildcard end)
  let separators = List.filter(for at in start..stop do
      at
    end,
    fn at -> protected_separator(template, at) end)
  List.length(separators) == 0
    && (List.length(slots) == 0 || List.length(slots) == List.length(gap))
end

fn span_candidate(template :: List<Token>,
  incoming :: List<Token>,
  left_width :: Int,
  right_width :: Int,
  head :: Edge,
  tail :: Edge) -> Option<Fit> do
  let left_stop = left_width - tail.width
  let right_stop = right_width - tail.width
  let left_gap = left_stop - head.width
  let right_gap = right_stop - head.width
  let matches = head.matches + tail.matches
  let words = head.words + tail.words
  if left_gap < 1 || right_gap < 1 do
    return None
  end
  let left_value = List.get(template, head.width)
  let right_value = List.get(incoming, head.width)
  let headless_floor = headless_anchor_floor(known_value(left_value)
      || left_value.kind == TokenKind.Span,
    typed_value(right_value))
  # An explicit terminal delimiter plus two matching words identifies a
  # variable-width suffix even for a short label. Elsewhere retain the
  # three-anchor floor; an ordinary short common prefix is not sufficient.
  let min_matches = if tail.width == 0 && head.width > 0 do
    2
  else if head.width == 0 do
    headless_floor
  else
    3
  end
  if !preserves_gap(template, head.width, left_stop, tail.width == 0)
    || matches < min_matches
    || words < 2
    || (head.width == 0 && (left_gap != 1 || right_gap != 1 || words < headless_floor)) do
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
  if left_value.space_before != right_value.space_before
    || tail.width == 0 && !(free_text(left_value) && free_text(right_value)) do
    return None
  end
  Some(Fit { matches: matches, wildcards: 1, change: SpanBetween(head.width, tail.width) })
end

fn aligned_edge(template :: List<Token>,
  incoming :: List<Token>,
  left_at :: Int,
  right_at :: Int,
  step :: Int,
  limit :: Int,
  edge :: Edge) -> Option<Edge> do
  if edge.width == limit do
    return Some(edge)
  end
  let left = List.get(template, left_at)
  let right = List.get(incoming, right_at)
  let equal = same_token(left, right)
  let wildcard = left.kind == TokenKind.Wildcard
    && left.space_before == right.space_before
    && !delimiter(right)
    && !assignment_at(template, left_at + 1)
    && !assignment_at(incoming, right_at + 1)
  if !equal && !wildcard do
    return None
  end
  let evidence = if equal && !delimiter(left) do
    1
  else
    0
  end
  let words = if evidence == 1 && word(left) do
    1
  else
    0
  end
  aligned_edge(template,
    incoming,
    left_at + step,
    right_at + step,
    step,
    limit,
    Edge { width: edge.width + 1, matches: edge.matches + evidence, words: edge.words + words })
end

# Existing patterns already specify the span boundary. Align fixed slots
# against both ends rather than rediscovering the gap from common text.
# This accepts observed wildcard values but cannot move the span or change
# a remaining literal. The same gap and assignment checks still apply.
fn fits_existing_span(template :: List<Token>,
  incoming :: List<Token>,
  left_width :: Int,
  right_width :: Int) -> Option<Fit> do
  let indices = List.filter(for at in 0..left_width do
      at
    end,
    fn at -> (List.get(template, at)).kind == TokenKind.Span end)
  if List.length(indices) != 1 || right_width < left_width do
    return None
  end
  let head_width = List.head(indices)
  let tail_width = left_width - head_width - 1
  let empty = Edge { width: 0, matches: 0, words: 0 }
  case aligned_edge(template, incoming, 0, 0, 1, head_width, empty) do
    Some(head) ->
      case aligned_edge(template,
        incoming,
        left_width - 1,
        right_width - 1,
        -1,
        tail_width,
        empty) do
        Some(tail) ->
          case span_candidate(template, incoming, left_width, right_width, head, tail) do
            Some(candidate) ->
              let wildcards = List.filter(template, fn item -> item.kind == TokenKind.Wildcard end)
              Some(Fit {
                matches: candidate.matches,
                wildcards: 1 + List.length(wildcards),
                change: Keep
              })
            None -> None
          end
        None -> None
      end
    None -> None
  end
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
  span_candidate(template, incoming, left_width, right_width, head, tail)
end

# A second, fixed-width value can differ outside the single variable-width
# gap. Support the two structurally anchored alignments without searching
# arbitrary token subsequences: a slot between a leading word and a
# terminal label, or a final slot after two exactly shared literal words.
fn fits_anchored_slot(template :: List<Token>,
  incoming :: List<Token>,
  left_width :: Int,
  right_width :: Int) -> Option<Fit> do
  let limit = if left_width < right_width do
    left_width - 1
  else
    right_width - 1
  end
  if limit < 3 do
    return None
  end
  let empty = Edge { width: 0, matches: 0, words: 0 }
  let head = shared_edge(template, incoming, 0, 0, 1, limit, empty)
  if head.width > 0 && head.width + 2 < limit do
    let at = head.width
    let left = List.get(template, at)
    let right = List.get(incoming, at)
    let following = List.get(template, at + 1)
    if fixed_value(left, right)
      && word(following)
      && same_token(following, List.get(incoming, at + 1))
      && !assignment_at(template, at + 1)
      && !assignment_at(incoming, at + 1) do
      let extended = shared_edge(template,
        incoming,
        at + 1,
        at + 1,
        1,
        limit,
        Edge { width: at + 1, matches: head.matches, words: head.words })
      let label = terminal_prefix(template, incoming, extended)
      if label.width > at + 1 && extra_slot_evidence(head.words, label.words - head.words, true) do
        case span_candidate(template, incoming, left_width, right_width, label, empty) do
          Some(candidate) -> return Some(Fit {
            matches: candidate.matches,
            wildcards: 2,
            change: candidate.change
          })
          None -> ()
        end
      end
    end
  end
  # The final value is not a tail anchor; the two preceding literal words
  # must be equal by right-aligned position and the gap must have a head.
  let tail_limit = limit - head.width
  if tail_limit < 3 || head.words == 0 do
    return None
  end
  let left = List.last(template)
  let right = List.last(incoming)
  if same_token(left, right) || !fixed_value(left, right) do
    return None
  end
  let penultimate = List.get(template, left_width - 2)
  let previous = List.get(template, left_width - 3)
  if !word(penultimate)
    || !word(previous)
    || !same_token(penultimate, List.get(incoming, right_width - 2))
    || !same_token(previous, List.get(incoming, right_width - 3)) do
    return None
  end
  let tail = shared_edge(template,
    incoming,
    left_width - 2,
    right_width - 2,
    -1,
    tail_limit,
    Edge { width: 1, matches: 0, words: 0 })
  if !extra_slot_evidence(head.words, tail.words, false) do
    return None
  end
  case span_candidate(template, incoming, left_width, right_width, head, tail) do
    Some(candidate) -> Some(Fit {
      matches: candidate.matches,
      wildcards: 2,
      change: candidate.change
    })
    None -> None
  end
end

pub fn fit(template :: List<Token>, incoming :: List<Token>, same_first :: Bool) -> Option<Fit> do
  let left_width = List.length(template)
  let right_width = List.length(incoming)
  case fits_existing_span(template, incoming, left_width, right_width) do
    Some(candidate) -> return Some(candidate)
    None -> ()
  end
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
    None ->
      case if same_first do
        fits_anchored_slot(template, incoming, left_width, right_width)
      else
        None
      end do
        Some(candidate) -> Some(candidate)
        None -> fixed
      end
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
        ++ generalize_slots(List.drop(template, List.length(template) - tail),
          List.drop(incoming, List.length(incoming) - tail),
          tail)
  end
end
