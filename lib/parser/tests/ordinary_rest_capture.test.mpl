from ParserRuntime.Cursor import scan_input
from ParserRuntime.Scan import (ParserCapture, ParserHoleClass, scan_hole)

test("rest captures the entire remaining text including spaces") do
  let src = scan_input("message café au lait ")
  case scan_hole(src, 8, Rest, None, 0) do
    Ok((stop, CapturedText(text))) ->
      assert_eq(stop, src.size)
      assert_eq(text, "café au lait ")
    _ -> panic("expected a remainder capture")
  end
end

test("rest preserves an empty ordinary remainder") do
  let src = scan_input("message ")
  case scan_hole(src, 8, Rest, None, 0) do
    Ok((stop, CapturedText(text))) ->
      assert_eq(stop, 8)
      assert_eq(text, "")
    _ -> panic("expected an empty remainder capture")
  end
end
