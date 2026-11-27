from RecordJson import JsonValue, parse_json_value

pub type SkeletonSegment do
  Literal(String)
  HoleRef(Int)
end deriving(Eq)

pub struct IndexedHole do
  n :: Int
  expr :: String
  type_hint :: Option<String>
end deriving(Eq)

pub struct IndexedCallSite do
  site_id :: U64
  skeleton_hash :: U64
  line :: Int
  end_line :: Int
  column :: Int
  symbol :: String
  level :: Option<Int>
  skeleton :: List<SkeletonSegment>
  holes :: List<IndexedHole>
end

fn member(value :: JsonValue, name :: String) -> JsonValue!String do
  case value do
    JsonObject(fields) ->
      case List.filter(fields, fn((key, _)) -> key == name end) do
        [] -> Ok(JsonNull)
        [(_, field)] -> Ok(field)
        _ -> Err("duplicate indexed call-site field: #{name}")
      end
    _ -> Err("expected an indexed call-site object")
  end
end

fn uint64(value :: JsonValue) -> U64!String do
  case value do
    JsonString(text) | JsonNumber(text) -> U64.parse(text)
    _ -> Err("expected an indexed UInt64 ID")
  end
end

fn integer(value :: JsonValue) -> Int!String do
  case value do
    JsonNumber(text) ->
      case String.to_int(text) do
        Some(number) -> Ok(number)
        None -> Err("invalid indexed integer")
      end
    _ -> Err("expected an indexed integer")
  end
end

fn string(value :: JsonValue) -> String!String do
  case value do
    JsonString(text) -> Ok(text)
    _ -> Err("expected an indexed string")
  end
end

fn items(value :: JsonValue) -> List<JsonValue>!String do
  case value do
    JsonArray(values) -> Ok(values)
    _ -> Err("expected an indexed array")
  end
end

fn decode_segment(value :: JsonValue) -> SkeletonSegment!String do
  case value do
    JsonObject([("lit", JsonString(text))]) -> Ok(Literal(text))
    JsonObject([("hole", reference)]) -> Ok(HoleRef(integer(reference)?))
    _ -> Err("expected a literal or hole reference in the indexed skeleton")
  end
end

fn decode_hole(value :: JsonValue) -> IndexedHole!String do
  let hint = case member(value, "type_hint")? do
    JsonNull -> None
    present -> Some(string(present)?)
  end
  Ok(IndexedHole {
    n: integer(member(value, "n")?)?,
    expr: string(member(value, "expr")?)?,
    type_hint: hint
  })
end

fn decode_site(row :: JsonValue) -> IndexedCallSite!String do
  let line = integer(member(row, "line")?)?
  let end_line = integer(member(row, "end_line")?)?
  let column = integer(member(row, "column")?)?
  let level = case member(row, "level")? do
    JsonNull -> None
    value -> Some(integer(value)?)
  end
  let segments = for value in items(member(row, "skeleton")?)? do
    decode_segment(value)?
  end
  let holes = for value in items(member(row, "holes")?)? do
    decode_hole(value)?
  end
  let by_number = Set.from_list(List.map(holes, fn hole -> hole.n end))
  if line < 1
    || end_line < line
    || column < 1
    || (case level do
      Some(n) -> n < 0 || n > 24
      None -> false
    end)
    || Set.size(by_number) != List.length(holes)
    || List.any(holes, fn hole -> hole.n < 0 end)
    || List.any(segments,
      fn segment -> case segment do
        HoleRef(n) -> !Set.contains(by_number, n)
        Literal(_) -> false
      end end) do
    return Err("invalid indexed call-site span, level, or hole reference")
  end
  Ok(IndexedCallSite {
    site_id: uint64(member(row, "site_id")?)?,
    skeleton_hash: uint64(member(row, "skeleton_hash")?)?,
    line: line,
    end_line: end_line,
    column: column,
    symbol: string(member(row, "symbol")?)?,
    level: level,
    skeleton: segments,
    holes: List.sort(holes, fn a, b -> a.n - b.n end)
  })
end

# The index stores one resolved call-site array per file. Parse the original
# JSON text so numeric IDs above signed Int64 retain their exact value.
pub fn decode_callsites(text :: String) -> List<IndexedCallSite>!String do
  let sites = for row in items(parse_json_value(text)?)? do
    decode_site(row)?
  end
  let ids = Set.from_list(List.map(sites, fn site -> site.site_id end))
  if Set.size(ids) != List.length(sites) do
    Err("duplicate site_id in indexed file")
  else
    Ok(sites)
  end
end

pub fn literals(site :: IndexedCallSite) -> List<String> do
  for segment in site.skeleton when case segment do
    Literal(_) -> true
    HoleRef(_) -> false
  end do
    case segment do
      Literal(value) -> value
      HoleRef(_) -> ""
    end
  end
end
