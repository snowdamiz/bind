from ParserRuntime.Cursor import scan_input
from ParserRuntime.Scan import (ParserCapture, ParserHoleClass, scan_hole)

test("until returns text before the first following literal without consuming it") do
  let value = "a café note with several ordinary words"
  let src = scan_input("message " <> value <> " | next | done")
  let literal = Some((" | ", scan_input(" | ")))
  case scan_hole(src, 8, Until, literal, 2) do
    Ok((stop, CapturedText(text))) ->
      assert_eq(stop, 8 + Bytes.length(Bytes.from_utf8(value)))
      assert_eq(text, value)
    _ -> panic("expected an until capture")
  end
end

test("until preserves an empty ordinary capture before the literal") do
  let src = scan_input("message  | next")
  let literal = Some((" | ", scan_input(" | ")))
  case scan_hole(src, 8, Until, literal, 1) do
    Ok((stop, CapturedText(text))) ->
      assert_eq(stop, 8)
      assert_eq(text, "")
    _ -> panic("expected an empty until capture")
  end
end
