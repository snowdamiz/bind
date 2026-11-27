pub struct Span do
  start_byte :: Int
  end_byte :: Int
  line :: Int
  column :: Int
  end_line :: Int
  end_column :: Int
end deriving(Json)

pub struct SourceRef do
  path :: String
  text :: String
  span :: Span
end deriving(Json)

pub struct Source do
  path :: String
  bytes :: Bytes
  octets :: List<Int>
  lines :: List<Int>
  size :: Int
end

pub fn new_source(path :: String, bytes :: Bytes) -> Source do
  let octets = Bytes.to_list(bytes)
  let size = Bytes.length(bytes)
  let starts = for at in 0..size when List.get(octets, at) == 10 do
    at + 1
  end
  Source { path: path, bytes: bytes, octets: octets, lines: [0] ++ starts, size: size }
end

pub fn byte(source :: Source, at :: Int) -> Int do
  if at < 0 || at >= source.size do
    -1
  else
    List.get(source.octets, at)
  end
end

pub fn slice(source :: Source, start :: Int, stop :: Int) -> String!String do
  let part = Bytes.slice(source.bytes, start, stop - start)?
  Bytes.to_utf8(part)
end

fn find_line(lines :: List<Int>, at :: Int, low :: Int, high :: Int) -> Int do
  if high - low <= 1 do
    return low
  end
  let mid = (low + high) / 2
  if at < List.get(lines, mid) do
    find_line(lines, at, low, mid)
  else
    find_line(lines, at, mid, high)
  end
end

pub fn span(source :: Source, start :: Int, stop :: Int) -> Span do
  let count = List.length(source.lines)
  let first = find_line(source.lines, start, 0, count)
  let last = find_line(source.lines, stop, 0, count)
  Span {
    start_byte: start,
    end_byte: stop,
    line: first + 1,
    column: start - List.get(source.lines, first) + 1,
    end_line: last + 1,
    end_column: stop - List.get(source.lines, last) + 1
  }
end

pub fn source_ref(source :: Source, start :: Int, stop :: Int) -> SourceRef!String do
  let text = slice(source, start, stop)?
  Ok(SourceRef { path: source.path, text: text, span: span(source, start, stop) })
end
