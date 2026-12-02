import Matcher
from Matcher import Step, Trie
from HoleClasses import HoleClass, ranked_wildcards

fn insert(trie :: Trie, template_id :: Int, shape :: List<Step>) -> Trie do
  case Matcher.add_template(trie, template_id, shape) do
    Ok(updated) -> updated
    Err(reason) -> panic(reason)
  end
end

fn expect_hit(trie :: Trie, body :: String, template_id :: Int, captures :: List<String>) do
  case Matcher.match_body(trie, body) do
    Ok(Some(hit)) ->
      assert_eq(hit.template_id, template_id)
      assert_eq(List.map(hit.captures, fn capture -> capture.text end), captures)
      let bytes = Bytes.from_utf8(body)
      for capture in hit.captures do
        case Bytes.slice(bytes, capture.start, capture.stop - capture.start) do
          Ok(raw) -> assert_eq(Bytes.to_utf8(raw), Ok(capture.text))
          Err(reason) -> panic(reason)
        end
      end
    Ok(None) -> panic("expected template #{template_id}")
    Err(reason) -> panic(reason)
  end
end

fn expect_miss(trie :: Trie, body :: String) do
  case Matcher.match_body(trie, body) do
    Ok(None) -> assert(true)
    Ok(Some(hit)) -> panic("unexpected template #{hit.template_id}")
    Err(reason) -> panic(reason)
  end
end

test("whole-body literal count wins across overlapping prefixes in either insertion order") do
  let literal_first = [
    Step.Literal("first"),
    Step.Wildcard(HoleClass.Word),
    Step.Wildcard(HoleClass.Word)
  ]
  let more_literals = [Step.Wildcard(HoleClass.Word), Step.Literal("second, third")]
  let equal_literals = [Step.Literal("first second"), Step.Wildcard(HoleClass.Word)]
  let first = Matcher.empty_trie()
    |> insert(1, literal_first)
    |> insert(10, more_literals)
  let second = Matcher.empty_trie()
    |> insert(10, more_literals)
    |> insert(1, literal_first)
  expect_hit(first, "first second third", 10, ["first"])
  expect_hit(second, "first second third", 10, ["first"])
  expect_hit(insert(first, 12, equal_literals), "first second third", 12, ["third"])
  expect_hit(first, "first second fallback", 1, ["second", "fallback"])
  expect_miss(first, "first second")
  expect_miss(first, "first second third extra")
end

test("identical normalized paths select the lowest ID and prior trie snapshots stay usable") do
  let shape = [Step.Literal("msg, code="), Step.Wildcard(HoleClass.Integer)]
  let first = Matcher.empty_trie()
    |> insert(90, shape)
  let second = first
    |> insert(7, [Step.Literal("msg code"), Step.Wildcard(HoleClass.Integer)])
  expect_hit(first, "msg code=+0007", 90, ["+0007"])
  expect_hit(insert(second, 11, shape), "msg code=+0007", 7, ["+0007"])
  expect_hit(second, "msg code=-9223372036854775808", 7, ["-9223372036854775808"])
  expect_miss(second, "msg code=9223372036854775808")
end

test("equal literal counts prefer literal then the ordered typed wildcard classes") do
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Literal("result"), Step.Wildcard(HoleClass.Rest)])
    |> insert(2, [Step.Literal("result"), Step.Wildcard(HoleClass.Word)])
    |> insert(3, [Step.Literal("result"), Step.Wildcard(HoleClass.Hex)])
    |> insert(4, [Step.Literal("result"), Step.Wildcard(HoleClass.Decimal)])
    |> insert(5, [Step.Literal("result"), Step.Wildcard(HoleClass.Integer)])
    |> insert(6, [Step.Literal("result=retry")])
    |> insert(7, [Step.Literal("result")])
  expect_hit(trie, "result=retry", 6, [])
  expect_hit(trie, "result=+0042", 5, ["+0042"])
  expect_hit(trie, "result=-3.50e+1", 4, ["-3.50e+1"])
  expect_hit(trie, "result=0xAf02", 3, ["0xAf02"])
  expect_hit(trie, "result=NaN", 2, ["NaN"])
  expect_hit(trie, "result=1e999", 3, ["1e999"])
  expect_hit(trie, "result=café 😺  ", 1, ["café 😺  "])
  expect_hit(trie, "result", 7, [])
end

test("UUID, IPv4, IPv6, and all supported timestamp forms bind original text") do
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Wildcard(HoleClass.Uuid)])
    |> insert(2, [Step.Wildcard(HoleClass.Ip)])
    |> insert(3, [Step.Wildcard(HoleClass.Time)])
  let uuid = "01234567-89AB-cdef-0123-456789abcdef"
  expect_hit(trie, uuid, 1, [uuid])
  for value in ["192.0.2.250", "::", "2001:db8::f", "::ffff:192.0.2.1", "1:2:3:4:5:6:192.0.2.1"] do
    expect_hit(trie, value, 2, [value])
  end
  for value in [
    "2026-11-26T14:38:27.123Z",
    "2026-11-26 14:38:27+02:30",
    "Nov  6 14:38:27",
    "26/Nov/2026:14:38:27 +0000",
    "[26/Nov/2026:14:38:27 +0000]"
  ] do
    expect_hit(trie, value, 3, [value])
  end
  for value in [
    "abcdef-89AB-cdef-0123-456789abcdef",
    "256.0.0.1",
    "2001:db8:::f",
    "::1::2",
    "1:2:3:4:5:6:7:8::",
    "ff:192.0.2.1::",
    "Nov,26 14:38:27",
    "Nov 32 14:38:27",
    "2026-02-30",
    "2026-13-26T14:38:27Z"
  ] do
    expect_miss(trie, value)
  end
end

test("quoted and JSON holes cross delimiters and require complete values") do
  let trie = Matcher.empty_trie()
    |> insert(5,
      [
        Step.Literal("payload="),
        Step.Wildcard(HoleClass.Quoted),
        Step.Wildcard(HoleClass.JsonValue),
        Step.Literal("end")
      ])
  let quoted = "\"café, end=\\\"ok\\\"\""
  let json_value = "{\"test\": [\"} end\", {\"x\": \"a,b\"}], \"n\": 4}"
  expect_hit(trie, "payload=" <> quoted <> ", " <> json_value <> " end", 5, [quoted, json_value])
  expect_hit(trie, "payload='' [1, true] end", 5, ["''", "[1, true]"])
  for value in [
    "payload='' [} end",
    "payload='' {x:4} end",
    "payload='' true end",
    "payload='' []suffix end",
    "payload='open [] end"
  ] do
    expect_miss(trie, value)
  end
end

test("redaction tokens match each hole class and retain their source spans") do
  let classes = [
    HoleClass.Uuid,
    HoleClass.Ip,
    HoleClass.Time,
    HoleClass.Quoted,
    HoleClass.JsonValue,
    HoleClass.Integer,
    HoleClass.Decimal,
    HoleClass.Hex,
    HoleClass.Word,
    HoleClass.Until,
    HoleClass.Rest
  ]
  for class in classes do
    let steps = if class == HoleClass.Until do
      [Step.Wildcard(class), Step.Literal("done")]
    else
      [Step.Wildcard(class)]
    end
    let trie = Matcher.empty_trie()
      |> insert(8, steps)
    for token in ["<card>", "<secret:jwt>", "<email:9f2c41d07a3b55e1>"] do
      let body = if class == HoleClass.Until do
        token <> " done"
      else
        token
      end
      expect_hit(trie, body, 8, [token])
    end
  end
  let int = Matcher.empty_trie()
    |> insert(1, [Step.Wildcard(HoleClass.Integer)])
  expect_miss(int, "<unknown:stuff>")
end

test("Word continues past a scrub marker to its lexical or attached boundary") do
  let word = Step.Wildcard(HoleClass.Word)
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Literal("client "), word])
    |> insert(2, [Step.Literal("attached "), word, Step.Literal("bar")])
    |> insert(3, [Step.Literal("status "), Step.Wildcard(HoleClass.Integer), Step.Literal("ok")])
    |> insert(4, [Step.Literal("route "), word, Step.Literal("foo"), word])
    |> insert(5, [Step.Literal("route "), word, Step.Literal("bar done")])
  expect_hit(trie, "client <ip>:8080", 1, ["<ip>:8080"])
  expect_hit(trie, "client <card>foo", 1, ["<card>foo"])
  expect_hit(trie, "client <ip>\u{2003}", 1, ["<ip>"])
  expect_hit(trie, "attached <card>bar", 2, ["<card>"])
  expect_hit(trie, "attached <card>foobar", 2, ["<card>foo"])
  expect_hit(trie, "attached <secret:jwt>é😺bar", 2, ["<secret:jwt>é😺"])
  expect_hit(trie, "status <card>ok", 3, ["<card>"])
  expect_hit(trie, "status <card>,ok", 3, ["<card>"])
  expect_hit(trie, "route <card>foobar done", 5, ["<card>foo"])
  expect_miss(trie, "status <card>bodyok")
end

test("attached literals can start inside the typed scanner's alphabet") do
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Literal("int "), Step.Wildcard(HoleClass.Integer), Step.Literal("23")])
    |> insert(2, [Step.Literal("d "), Step.Wildcard(HoleClass.Decimal), Step.Literal(".")])
    |> insert(3, [Step.Literal("ip "), Step.Wildcard(HoleClass.Ip), Step.Literal(".")])
    |> insert(4, [Step.Literal("ip "), Step.Wildcard(HoleClass.Ip), Step.Literal(":ok")])
    |> insert(5, [Step.Literal("hex "), Step.Wildcard(HoleClass.Hex), Step.Literal("end")])
    |> insert(6, [Step.Literal("hex "), Step.Wildcard(HoleClass.Hex), Step.Literal("x")])
    |> insert(7, [Step.Literal("d "), Step.Wildcard(HoleClass.Decimal), Step.Literal(".秒")])
  expect_hit(trie, "int 123", 1, ["1"])
  expect_hit(trie, "int 1=23", 1, ["1"])
  expect_hit(trie, "d 42.", 2, ["42"])
  # The settled decimal grammar requires a digit after a consumed point.
  expect_miss(trie, "d 42..")
  expect_hit(trie, "ip 192.0.2.1.", 3, ["192.0.2.1"])
  expect_hit(trie, "ip 2001:db8::1:ok", 4, ["2001:db8::1"])
  expect_hit(trie, "hex 123end", 5, ["123"])
  expect_hit(trie, "hex 0xAfend", 5, ["0xAf"])
  expect_hit(trie, "hex 0x", 6, ["0"])
  expect_hit(trie, "d 42.秒", 7, ["42"])
  expect_miss(trie, "int 922337203685477580823")
  expect_miss(trie, "d 1e999.")
  expect_miss(trie, "ip 999.0.2.1.")
  expect_miss(trie, "hex 0xend")
end

test("each attached scalar edge uses its first fitting literal occurrence") do
  let int = Step.Wildcard(HoleClass.Integer)
  let word = Step.Wildcard(HoleClass.Word)
  let early = [int, Step.Literal("3"), word]
  let late = [int, Step.Literal("4"), word]
  let more_literals = [int, Step.Literal("4"), word, Step.Literal(" tail")]
  let trie = Matcher.empty_trie()
    |> insert(20, early)
    |> insert(10, late)
  let reverse = Matcher.empty_trie()
    |> insert(10, late)
    |> insert(20, early)
  expect_hit(trie, "123345", 20, ["12", "345"])
  expect_hit(reverse, "123345", 20, ["12", "345"])
  expect_hit(insert(trie, 25, [int, Step.Literal("33"), word]), "123345", 25, ["12", "45"])
  expect_hit(insert(trie, 30, more_literals), "123345 tail", 30, ["1233", "5"])
  let first = insert(Matcher.empty_trie(), 40, [int, Step.Literal("3"), int])
  expect_miss(first, "31233")
  expect_miss(first, String.repeat("0", 65535) <> "3")
  expect_hit(first, String.repeat("0", 65534) <> "31", 40, [String.repeat("0", 65534), "1"])
  let ip = insert(Matcher.empty_trie(), 50, [Step.Wildcard(HoleClass.Ip), Step.Literal("."), word])
  expect_miss(ip, "192.0.2.1.extra")
end

test("until tries the earliest complete suffix, permits empty captures, and stops at eight tokens") do
  let trie = Matcher.empty_trie()
    |> insert(5,
      [
        Step.Literal("訊息="),
        Step.Wildcard(HoleClass.Until),
        Step.Literal("status"),
        Step.Wildcard(HoleClass.Integer),
        Step.Wildcard(HoleClass.Rest)
      ])
  expect_hit(trie,
    "訊息=\u{2003}café, 😺\tstatus pending status=+0204\r",
    5,
    ["café, 😺\tstatus pending", "+0204", ""])
  expect_hit(trie, "訊息 status=1 status=2", 5, ["", "1", "status=2"])
  expect_hit(trie, "訊息 a b c d e f g h status=1", 5, ["a b c d e f g h", "1", ""])
  expect_miss(trie, "訊息 a b c d e f g h i status=1")
  expect_miss(trie, "訊息 error status=bad")
end

test("capture spans identify repeated values by their byte offsets") do
  let trie = Matcher.empty_trie()
    |> insert(1,
      [
        Step.Literal("😺"),
        Step.Wildcard(HoleClass.Word),
        Step.Literal("then"),
        Step.Wildcard(HoleClass.Word)
      ])
  case Matcher.match_body(trie, "😺=é then=é") do
    Ok(Some(hit)) ->
      let offsets = for capture in hit.captures do
        (capture.start, capture.stop)
      end
      assert_eq(offsets, [(5, 7), (13, 15)])
    _ -> panic("expected both captures")
  end
end

test("literal and wildcard edges can meet inside a token without erasing separators") do
  let trie = Matcher.empty_trie()
    |> insert(1,
      [
        Step.Literal("order "),
        Step.Wildcard(HoleClass.Word),
        Step.Literal(" paid "),
        Step.Wildcard(HoleClass.Integer),
        Step.Literal(" in "),
        Step.Wildcard(HoleClass.Integer),
        Step.Literal("ms")
      ])
    |> insert(2, [Step.Literal("user:"), Step.Wildcard(HoleClass.Word)])
    |> insert(3, [Step.Literal("⏱["), Step.Wildcard(HoleClass.Integer), Step.Literal("]")])
    |> insert(4, [Step.Literal("state "), Step.Wildcard(HoleClass.Word), Step.Literal(".")])
    |> insert(5, [Step.Literal("payload["), Step.Wildcard(HoleClass.JsonValue), Step.Literal("]")])
    |> insert(6, [Step.Literal("split "), Step.Wildcard(HoleClass.Word), Step.Literal(":ok end")])
  expect_hit(trie, "order ord_8f2a paid 1999 in 212ms", 1, ["ord_8f2a", "1999", "212"])
  expect_hit(trie, "user:é😺", 2, ["é😺"])
  expect_hit(trie, "⏱[-42]", 3, ["-42"])
  expect_hit(trie, "⏱[<secret:jwt>]", 3, ["<secret:jwt>"])
  expect_hit(trie, "state valid.", 4, ["valid"])
  expect_hit(trie, "payload[[\"深\", \"valid\"]]", 5, ["[\"深\", \"valid\"]"])
  expect_hit(trie, "split café:ok=end", 6, ["café"])
  for line in [
    "orderord_8f2a paid 1999 in 212ms",
    "order ord_8f2apaid 1999 in 212ms",
    "order ord_8f2a paid1999 in 212ms",
    "useré😺",
    "⏱[-42}",
    "split café:okend"
  ] do
    expect_miss(trie, line)
  end
end

test("time prefers a complete longer timestamp and falls back to a matching date") do
  let time = Step.Wildcard(HoleClass.Time)
  let word = Step.Wildcard(HoleClass.Word)
  let trie = Matcher.empty_trie()
    |> insert(1, [time, word, Step.Wildcard(HoleClass.Rest)])
  expect_hit(trie,
    "2026-11-26 14:38:27+02:30 café detail",
    1,
    ["2026-11-26 14:38:27+02:30", "café", "detail"])
  expect_hit(trie, "2026-11-26 14:38:27+02:30", 1, ["2026-11-26", "14:38:27+02:30", ""])
  let more_literals = insert(trie, 2, [time, Step.Literal(" 14:38:27+02:30 detail")])
  expect_hit(more_literals, "2026-11-26 14:38:27+02:30 detail", 2, ["2026-11-26"])
  let fraction_suffix = insert(Matcher.empty_trie(), 3, [time, Step.Literal(".123Z")])
  expect_hit(fraction_suffix, "2026-11-26T14:38:27.123Z", 3, ["2026-11-26T14:38:27"])
end

test("later until anchors can win with more literals and repeated anchors can miss") do
  let trie = Matcher.empty_trie()
    |> insert(10,
      [Step.Wildcard(HoleClass.Until), Step.Literal("first"), Step.Wildcard(HoleClass.Rest)])
    |> insert(20, [Step.Wildcard(HoleClass.Until), Step.Literal("second done")])
  expect_hit(trie, "a first second done", 20, ["a first"])
  let repeats = for _ in 0..32 do
    [Step.Wildcard(HoleClass.Until), Step.Literal("anchor")]
  end
  let shape = List.flatten(repeats) ++ [Step.Literal("missing")]
  let repeated = Matcher.empty_trie()
    |> insert(1, shape)
  expect_miss(repeated, String.repeat("anchor ", 128))
  expect_hit(repeated,
    String.repeat("anchor ", 32) <> "missing",
    1,
    for _ in 0..32 do
      ""
    end)
end

test("until can bind a joined delimiter within its eight-token limit") do
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Literal("msg["), Step.Wildcard(HoleClass.Until), Step.Literal("]")])
  expect_hit(trie, "msg[日本, 🐈]", 1, ["日本, 🐈"])
  expect_hit(trie, "msg[]", 1, [""])
  expect_hit(trie, "msg[a b c d e f g h]", 1, ["a b c d e f g h"])
  expect_miss(trie, "msg[a b c d e f g h i]")
end

test("overlapping joined anchors preserve the earliest successful capture split") do
  let until = Step.Wildcard(HoleClass.Until)
  let shape = [until, Step.Literal("a"), until, Step.Literal("a"), until, Step.Literal("z")]
  let trie = insert(Matcher.empty_trie(), 1, shape)
  expect_miss(trie, String.repeat("a", 1024))
  expect_hit(trie, "αaaaßz", 1, ["α", "", "aß"])
end

test("the byte cap accepts dense and long records and reports oversized input") do
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Wildcard(HoleClass.Rest)])
  let dense = String.repeat("x,", 32768)
  let wide = String.repeat("😺", 16384)
  expect_hit(trie, dense, 1, [dense])
  expect_hit(trie, wide, 1, [wide])
  expect_hit(trie, "", 1, [""])
  case Matcher.match_body(trie, wide <> "x") do
    Err(reason) -> assert_eq(reason, "matcher body exceeds 65536 bytes")
    Ok(_) -> panic("oversized body was accepted")
  end
end

test("the trie rejects invalid variable placements and excessive normalized template depth") do
  let trie = Matcher.empty_trie()
  for shape in [
    [],
    [Step.Literal(" ,=")],
    [Step.Wildcard(HoleClass.Until)],
    [Step.Wildcard(HoleClass.Until), Step.Wildcard(HoleClass.Word)],
    [Step.Wildcard(HoleClass.Rest), Step.Literal("tail")],
    [Step.Literal(String.repeat("x ", 129))]
  ] do
    case Matcher.add_template(trie, 1, shape) do
      Err(_) -> assert(true)
      Ok(_) -> panic("invalid shape was accepted")
    end
  end
  let limit = String.repeat("x ", 128)
  expect_hit(insert(trie, 1, [Step.Literal(limit)]), limit, 1, [])
end

fn expect_capture_offsets(trie :: Trie,
  text :: String,
  template_id :: Int,
  spans :: List<(Int, Int, String)>) do
  case Matcher.match_body(trie, text) do
    Ok(Some(hit)) ->
      assert_eq(hit.template_id, template_id)
      assert_eq(List.map(hit.captures,
          fn capture -> (capture.start, capture.stop, capture.text) end),
        spans)
    _ -> panic("expected capture spans")
  end
end

test("delimiter-normalized templates preserve exact hole offsets and ID ordering") do
  let shape = [
    Step.Literal("A "),
    Step.Wildcard(HoleClass.Word),
    Step.Wildcard(HoleClass.Until),
    Step.Literal(" Z")
  ]
  let variant = [
    Step.Literal("A\u{3000}"),
    Step.Wildcard(HoleClass.Word),
    Step.Wildcard(HoleClass.Until),
    Step.Literal("=Z")
  ]
  let first = Matcher.empty_trie()
    |> insert(19, shape)
    |> insert(7, variant)
  let second = Matcher.empty_trie()
    |> insert(7, variant)
    |> insert(19, shape)
  for trie in [first, second] do
    expect_capture_offsets(trie,
      "A\u{00a0}é,β\u{2003}😺=Z",
      7,
      [(3, 5, "é"), (6, 15, "β\u{2003}😺")])
    expect_capture_offsets(trie, "A=é, Z", 7, [(2, 4, "é"), (6, 6, "")])
    expect_capture_offsets(trie,
      "A=é,1 2 3 4 5 6 7 8=Z",
      7,
      [(2, 4, "é"), (5, 20, "1 2 3 4 5 6 7 8")])
    expect_miss(trie, "A=é,1 2 3 4 5 6 7 8 9=Z")
  end
end

test("joined Unicode literal boundaries and final rest keep raw byte spans") do
  let trie = Matcher.empty_trie()
    |> insert(1, [Step.Literal("前:"), Step.Wildcard(HoleClass.Word), Step.Literal(":後")])
    |> insert(2, [Step.Literal("tail "), Step.Wildcard(HoleClass.Rest)])
  expect_capture_offsets(trie, "前:é😺:後", 1, [(4, 10, "é😺")])
  expect_capture_offsets(trie, "tail\u{00a0}é,😺\u{2003}", 2, [(6, 16, "é,😺\u{2003}")])
  expect_capture_offsets(trie, "tail\u{3000}", 2, [(7, 7, "")])
end

test("whole-token sibling lookup preserves exact UTF-8 literals, misses and wildcard priority") do
  let base = Matcher.empty_trie()
    |> insert(9, [Step.Wildcard(HoleClass.Word), Step.Wildcard(HoleClass.Word)])
    |> insert(10, [Step.Literal("cache "), Step.Wildcard(HoleClass.Integer)])
    |> insert(11, [Step.Literal("café "), Step.Wildcard(HoleClass.Integer)])
    |> insert(12, [Step.Literal("cafeteria "), Step.Wildcard(HoleClass.Integer)])
    |> insert(13, [Step.Literal("caff "), Step.Wildcard(HoleClass.Integer)])
  expect_hit(base, "café,=+7", 11, ["+7"])
  expect_hit(base, "cache 8", 10, ["8"])
  expect_hit(base, "cafeteria 9", 12, ["9"])
  expect_hit(base, "caff 10", 13, ["10"])
  expect_hit(base, "cafés 11", 9, ["cafés", "11"])
  expect_miss(base, "café")
  case Matcher.match_body(base, "café,=+7") do
    Ok(Some(hit)) ->
      let capture = List.head(hit.captures)
      assert_eq(capture.start, 7)
      assert_eq(capture.stop, 9)
    _ -> panic("expected exact UTF-8 literal and integer capture")
  end
  let joined = insert(base, 14, [Step.Literal("ca"), Step.Wildcard(HoleClass.Integer)])
  expect_hit(joined, "ca42", 14, ["42"])
  expect_hit(joined, "café,=+7", 11, ["+7"])
  expect_miss(base, "ca42")
end

test("ranked sparse wildcard edges preserve order across insertion and trie snapshots") do
  let word = [Step.Literal("result "), Step.Wildcard(HoleClass.Word)]
  let integer = [Step.Literal("result "), Step.Wildcard(HoleClass.Integer)]
  let uuid = [Step.Literal("result "), Step.Wildcard(HoleClass.Uuid)]
  let first = Matcher.empty_trie() |> insert(1, word)
  let forward = first |> insert(30, integer) |> insert(40, uuid)
  let reverse = Matcher.empty_trie() |> insert(40, uuid) |> insert(30, integer) |> insert(1, word)
  for trie in [forward, reverse] do
    expect_hit(trie, "result -7", 30, ["-7"])
    expect_hit(trie, "result 01234567-89AB-cdef-0123-456789abcdef", 40,
      ["01234567-89AB-cdef-0123-456789abcdef"])
    expect_hit(trie, "result café", 1, ["café"])
  end
  expect_hit(first, "result -7", 1, ["-7"])
  let replacement = insert(forward, 3, integer)
  expect_hit(replacement, "result -7", 3, ["-7"])
  expect_hit(forward, "result -7", 30, ["-7"])
end

test("ranked wildcard membership uses absolute ranks and ignores duplicate classes") do
  assert_eq(List.length(ranked_wildcards([])), 0)
  let ranked = ranked_wildcards([HoleClass.Word, HoleClass.Integer, HoleClass.Word, HoleClass.Uuid])
  assert_eq(List.length(ranked), 3)
  let (first, first_rank) = List.get(ranked, 0)
  let (second, second_rank) = List.get(ranked, 1)
  let (third, third_rank) = List.get(ranked, 2)
  assert(first == HoleClass.Uuid)
  assert(second == HoleClass.Integer)
  assert(third == HoleClass.Word)
  assert_eq([first_rank, second_rank, third_rank], [1, 6, 9])
  let reversed = [HoleClass.Rest, HoleClass.Until, HoleClass.Word, HoleClass.Hex,
    HoleClass.Decimal, HoleClass.Integer, HoleClass.JsonValue, HoleClass.Quoted, HoleClass.Time,
    HoleClass.Ip, HoleClass.Uuid]
  let all = ranked_wildcards(reversed)
  assert_eq(List.length(all), 11)
  for index in 0..11 do
    let (class, rank) = List.get(all, index)
    assert(class == List.get(reversed, 10 - index))
    assert_eq(rank, index + 1)
  end
end
