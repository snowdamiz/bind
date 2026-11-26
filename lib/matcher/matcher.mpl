from HoleClasses import HoleClass, typed_ends, wildcard_order
from MatchTokens import TextBody, slice_text, tokenize

pub type Step do
  Literal(String)
  Wildcard(HoleClass)
end

pub struct Capture do
  text :: String
  start :: Int
  stop :: Int
end

pub struct Match do
  template_id :: Int
  captures :: List<Capture>
end

struct Terminal do
  template_id :: Int
  literals :: Int
end

struct Node do
  id :: Int
  terminal :: Option<Terminal>
  literals :: Map<String, Node>
  wildcards :: Map<HoleClass, Node>
  max_literals :: Int
end

pub struct Trie do
  root :: Node
  next_id :: Int
end

fn empty_node(id :: Int) -> Node do
  Node { id: id, terminal: None, literals: Map.new(), wildcards: Map.new(), max_literals: -1 }
end

pub fn empty_trie() -> Trie do
  Trie { root: empty_node(0), next_id: 1 }
end

fn normalize(steps :: List<Step>, normalized :: List<Step>) -> List<Step>!String do
  if List.length(normalized) > 128 do
    return Err("matcher template exceeds 128 steps")
  end
  if List.length(steps) == 0 do
    return Ok(normalized)
  end
  let part = case List.head(steps) do
    Literal(text) ->
      let body = tokenize(text)?
      Ok(for token in body.tokens do
        Literal(token.text)
      end)
    Wildcard(class) -> Ok([Wildcard(class)])
  end
  normalize(List.tail(steps), normalized ++ part?)
end

fn count_literals(steps :: List<Step>, count :: Int) -> Int!String do
  if List.length(steps) == 0 do
    return Ok(count)
  end
  let rest = List.tail(steps)
  case List.head(steps) do
    Literal(_) -> count_literals(rest, count + 1)
    Wildcard(HoleClass.Until) ->
      if List.length(rest) == 0 do
        return Err("until requires a following literal token")
      end
      case List.head(rest) do
        Literal(_) -> count_literals(rest, count)
        _ -> Err("until requires a following literal token")
      end
    Wildcard(HoleClass.Rest) when List.length(rest) > 0 -> Err("rest must be the final step")
    Wildcard(_) -> count_literals(rest, count)
  end
end

fn find_child<K>(children :: Map<K, Node>, key :: K) -> Option<Node> where K: Eq do
  if Map.has_key(children, key) do
    Some(Map.get(children, key))
  else
    None
  end
end

fn insert_child(child :: Option<Node>,
  remaining :: List<Step>,
  terminal :: Terminal,
  next_id :: Int) -> (Node, Int) do
  case child do
    Some(existing) -> insert(existing, remaining, terminal, next_id)
    None -> insert(empty_node(next_id), remaining, terminal, next_id + 1)
  end
end

fn insert(node :: Node, steps :: List<Step>, terminal :: Terminal, next_id :: Int) -> (Node, Int) do
  let node = if terminal.literals > node.max_literals do
    %{node | max_literals: terminal.literals}
  else
    node
  end
  if List.length(steps) == 0 do
    let winner = case node.terminal do
      Some(existing) when existing.template_id <= terminal.template_id -> existing
      _ -> terminal
    end
    return (%{node | terminal: Some(winner)}, next_id)
  end
  let remaining = List.tail(steps)
  case List.head(steps) do
    Literal(text) ->
      let (child, next_id) = insert_child(find_child(node.literals, text),
        remaining,
        terminal,
        next_id)
      (%{node | literals: Map.put(node.literals, text, child)}, next_id)
    Wildcard(class) ->
      let (child, next_id) = insert_child(find_child(node.wildcards, class),
        remaining,
        terminal,
        next_id)
      (%{node | wildcards: Map.put(node.wildcards, class, child)}, next_id)
  end
end

pub fn add_template(trie :: Trie, template_id :: Int, shape :: List<Step>) -> Trie!String do
  let steps = normalize(shape, [])?
  if List.length(steps) == 0 do
    return Err("matcher template has no steps")
  end
  let literals = count_literals(steps, 0)?
  let (root, next_id) = insert(trie.root,
    steps,
    Terminal { template_id: template_id, literals: literals },
    trie.next_id)
  Ok(Trie { root: root, next_id: next_id })
end

struct Span do
  start :: Int
  stop :: Int
end

struct Hit do
  terminal :: Terminal
  spans :: List<Span>
end

struct Search do
  seen :: Set<(Int, Int)>
  best :: Option<Hit>
end

fn can_win(best :: Option<Hit>, literals :: Int) -> Bool do
  case best do
    Some(hit) -> literals > hit.terminal.literals
    None -> literals >= 0
  end
end

fn capture_span(body :: TextBody, index :: Int, next :: Int) -> Span do
  let start = if index < body.count do
    List.get(body.tokens, index).start
  else
    body.size
  end
  let stop = if next > index do
    List.get(body.tokens, next - 1).stop
  else
    start
  end
  Span { start: start, stop: stop }
end

fn walk_until(child :: Node,
  body :: TextBody,
  index :: Int,
  anchor :: Int,
  spans :: List<Span>,
  search :: Search) -> Search do
  if anchor >= body.count || anchor - index > 8 || !can_win(search.best, child.max_literals) do
    return search
  end
  let token = List.get(body.tokens, anchor)
  let search = if Map.has_key(child.literals, token.text) do
    walk(child, body, anchor, List.append(spans, capture_span(body, index, anchor)), search)
  else
    search
  end
  walk_until(child, body, index, anchor + 1, spans, search)
end

fn walk_wildcard(class :: HoleClass,
  child :: Node,
  body :: TextBody,
  index :: Int,
  spans :: List<Span>,
  search :: Search) -> Search do
  if !can_win(search.best, child.max_literals) do
    return search
  end
  case class do
    HoleClass.Rest ->
      let start = capture_span(body, index, index).start
      walk(child,
        body,
        body.count,
        List.append(spans, Span { start: start, stop: body.size }),
        search)
    HoleClass.Until -> walk_until(child, body, index, index, spans, search)
    _ when index == body.count -> search
    _ ->
      List.reduce(typed_ends(class, body, index),
        search,
        fn current, next -> walk(child,
          body,
          next,
          List.append(spans, capture_span(body, index, next)),
          current) end)
  end
end

fn walk(node :: Node,
  body :: TextBody,
  index :: Int,
  spans :: List<Span>,
  search :: Search) -> Search do
  let position = (node.id, index)
  if !can_win(search.best, node.max_literals) || Set.contains(search.seen, position) do
    return search
  end
  # Each node has one template prefix. At a repeated cursor, the first arrival
  # already explored the same suffix with the preferred capture split.
  let search = %{search | seen: Set.add(search.seen, position)}
  let search = if index == body.count do
    case node.terminal do
      Some(terminal) when can_win(search.best, terminal.literals) ->
        %{search | best: Some(Hit { terminal: terminal, spans: spans })}
      _ -> search
    end
  else
    let token = List.get(body.tokens, index)
    if Map.has_key(node.literals, token.text) do
      walk(Map.get(node.literals, token.text), body, index + 1, spans, search)
    else
      search
    end
  end
  if Map.size(node.wildcards) == 0 do
    return search
  end
  List.reduce(wildcard_order(),
    search,
    fn current, class -> if Map.has_key(node.wildcards, class) do
      walk_wildcard(class, Map.get(node.wildcards, class), body, index, spans, current)
    else
      current
    end end)
end

pub fn match_body(trie :: Trie, text :: String) -> Option<Match>!String do
  let body = tokenize(text)?
  let search = walk(trie.root, body, 0, [], Search { seen: Set.new(), best: None })
  case search.best do
    Some(hit) ->
      let captures = for span in hit.spans do
        Capture {
          text: slice_text(body.raw, span.start, span.stop),
          start: span.start,
          stop: span.stop
        }
      end
      Ok(Some(Match { template_id: hit.terminal.template_id, captures: captures }))
    None -> Ok(None)
  end
end
