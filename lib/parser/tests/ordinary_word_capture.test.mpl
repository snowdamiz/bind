from ParserRuntime.Cursor import scan_input
from ParserRuntime.Scan import (ParserCapture, ParserHoleClass, scan_hole)

test("word captures the non-space run without following text") do
  let src = scan_input("sample café next")
  case scan_hole(src, 7, Word, None, 0) do
    Ok((stop, CapturedText(value))) ->
      assert_eq(stop, 12)
      assert_eq(value, "café")
    _ -> panic("expected a word capture")
  end
end

test("word respects the following-literal bound inside a non-space run") do
  let src = scan_input("sample alpha/next")
  let literal = Some(("/next", scan_input("/next")))
  case scan_hole(src, 7, Word, literal, 1) do
    Ok((stop, CapturedText(value))) ->
      assert_eq(stop, 12)
      assert_eq(value, "alpha")
    _ -> panic("expected a bounded word capture")
  end
end
