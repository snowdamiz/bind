import MatchTokens
from ParserRuntime.Cursor import ScanInput

fn expect_size(source :: ScanInput) do
  assert_eq(source.size, 65536)
end

# These are ordinary valid records at the documented body-size boundary.
# Keep this file separate so focused small-record development checks need
# not execute the full-size regression file.
test("the byte limit preserves one maximal ASCII or multibyte token") do
  for value in [String.repeat("x", 65536), String.repeat("😺", 16384)] do
    case MatchTokens.tokenize(value) do
      Ok(body) ->
        expect_size(body.source)
        assert_eq(body.count, 1)
        assert_eq(List.length(body.tokens), 1)
        let token = List.get(body.tokens, 0)
        assert_eq((token.start, token.stop), (0, 65536))
        assert_eq(MatchTokens.slice_text(body.source, token.start, token.stop), value)
      Err(reason) -> panic(reason)
    end
  end
end

test("all separators at the byte limit produce no tokens") do
  case MatchTokens.tokenize(String.repeat(",", 65536)) do
    Ok(body) ->
      expect_size(body.source)
      assert_eq(body.count, 0)
      assert_eq(List.length(body.tokens), 0)
    Err(reason) -> panic(reason)
  end
end

test("dense valid records at the byte limit preserve every ordered span") do
  case MatchTokens.tokenize(String.repeat("x,", 32768)) do
    Ok(body) ->
      expect_size(body.source)
      assert_eq(body.count, 32768)
      assert_eq(List.length(body.tokens), body.count)
      for index in 0..body.count do
        let token = List.get(body.tokens, index)
        assert_eq((token.start, token.stop), (2 * index, 2 * index + 1))
        assert_eq(MatchTokens.slice_text(body.source, token.start, token.stop), "x")
      end
    Err(reason) -> panic(reason)
  end
end

test("the byte limit rejects an otherwise valid record one byte over") do
  case MatchTokens.tokenize(String.repeat("😺", 16384) <> "x") do
    Err(reason) -> assert_eq(reason, "matcher body exceeds 65536 bytes")
    Ok(_) -> panic("oversized body was accepted")
  end
end
