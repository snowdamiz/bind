import MatchTokens
from ParserRuntime.Cursor import ScanInput

fn expect_source(source :: ScanInput, text :: String) do
  assert_eq(source.size, Bytes.length(Bytes.from_utf8(text)))
  assert_eq(Bytes.to_utf8(source.raw), Ok(text))
  assert_eq(source.bytes, Bytes.to_list(Bytes.from_utf8(text)))
end

fn expect_tokens(text :: String, spans :: List<(Int, Int)>, values :: List<String>) do
  case MatchTokens.tokenize(text) do
    Ok(body) ->
      expect_source(body.source, text)
      assert_eq(body.count, List.length(spans))
      assert_eq(List.length(body.tokens), body.count)
      assert_eq(List.map(body.tokens, fn token -> (token.start, token.stop) end), spans)
      assert_eq(List.map(body.tokens,
          fn token -> MatchTokens.slice_text(body.source, token.start, token.stop) end),
        values)
    Err(reason) -> panic(reason)
  end
end

test("empty and mixed delimiters never emit empty tokens") do
  expect_tokens("", [], [])
  expect_tokens("x", [(0, 1)], ["x"])
  expect_tokens("é😺", [(0, 6)], ["é😺"])
  expect_tokens(" \t,=\u{0085}\u{00a0}\u{2003}\r\n", [], [])
  expect_tokens(" \tα\u{00a0}😺,\u{2003}=é\r\n",
    [(2, 4), (6, 10), (15, 17)],
    ["α", "😺", "é"])
end

test("every separator retains its exact UTF-8 width at all token boundaries") do
  let table = [
    ("\t", 1),
    ("\n", 1),
    ("\u{000b}", 1),
    ("\u{000c}", 1),
    ("\r", 1),
    (" ", 1),
    (",", 1),
    ("=", 1),
    ("\u{0085}", 2),
    ("\u{00a0}", 2),
    ("\u{1680}", 3),
    ("\u{2000}", 3),
    ("\u{2001}", 3),
    ("\u{2002}", 3),
    ("\u{2003}", 3),
    ("\u{2004}", 3),
    ("\u{2005}", 3),
    ("\u{2006}", 3),
    ("\u{2007}", 3),
    ("\u{2008}", 3),
    ("\u{2009}", 3),
    ("\u{200a}", 3),
    ("\u{2028}", 3),
    ("\u{2029}", 3),
    ("\u{202f}", 3),
    ("\u{205f}", 3),
    ("\u{3000}", 3)
  ]
  for entry in table do
    let (sep, width) = entry
    expect_tokens("A" <> sep <> "é", [(0, 1), (1 + width, 3 + width)], ["A", "é"])
    expect_tokens(sep <> "é" <> sep, [(width, width + 2)], ["é"])
    expect_tokens("A" <> sep <> sep <> "é", [(0, 1), (1 + 2 * width, 3 + 2 * width)], ["A", "é"])
    expect_tokens(sep <> sep, [], [])
  end
end

test("nearby nonseparators and UTF-8 continuation bytes remain inside maximal spans") do
  let table = [
    ("\u{0008}", 1),
    ("\u{000e}", 1),
    ("\u{001c}", 1),
    ("\u{0084}", 2),
    ("\u{00a1}", 2),
    ("\u{1681}", 3),
    ("\u{200b}", 3),
    ("\u{202a}", 3),
    ("\u{2060}", 3),
    ("\u{3001}", 3),
    ("\u{feff}", 3),
    ("😺", 4),
    ("\u{0301}", 2),
    (":", 1),
    ("!", 1)
  ]
  for entry in table do
    let (scalar, width) = entry
    let token = "a" <> scalar <> "B"
    expect_tokens("\u{2003}" <> token <> "=z" <> scalar,
      [(3, 5 + width), (6 + width, 7 + 2 * width)],
      [token, "z" <> scalar])
  end
  expect_tokens("A:é😺!?=", [(0, 10)], ["A:é😺!?"])
end

test("early EOF at and around leaf byte budgets preserves the complete token") do
  for size in [31, 32, 33, 63, 64, 65] do
    let word = String.repeat("x", size)
    expect_tokens(word, [(0, size)], [word])
    expect_tokens(String.repeat(",", size), [], [])
    let line = String.repeat("a", size - 5) <> "\u{2003}é"
    expect_tokens(line, [(0, size - 5), (size - 2, size)], [String.repeat("a", size - 5), "é"])
  end
end

test("ordered collection across leaves preserves mixed-width repeated token spans") do
  for count in [31, 32, 33, 63, 64, 65, 256] do
    let spans = for index in 0..count do
      (1 + 6 * index, 3 + 6 * index)
    end
    let values = for _ in 0..count do
      "é"
    end
    expect_tokens("," <> String.repeat("é\u{2003}=", count) <> "\t", spans, values)
  end
end

test("bounded long nonseparator runs and long separator runs preserve byte offsets") do
  let word = String.repeat("😺", 256)
  expect_tokens(String.repeat(" ", 512) <> word <> "\u{00a0}z",
    [(512, 1536), (1538, 1539)],
    [word, "z"])
end
