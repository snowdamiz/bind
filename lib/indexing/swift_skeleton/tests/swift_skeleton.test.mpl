from Bindings.Treesitter import scan_file
from SwiftFacts import SwiftFileFacts, SourceSpan, constant_value, decode_file_facts
from SwiftSkeleton import (
  MessageStyle,
  SwiftSegment,
  Completeness,
  SwiftMessageSkeleton,
  reconstruct_swift,
  wrapper_frame,
  apply_frame
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn fixture(name :: String) -> (Bytes, SwiftFileFacts) do
  let path = "fixtures/#{name}.swift"
  let source = require(File.read_bytes(path, 0, 65536))
  let facts = require(decode_file_facts(path, require(scan_file("swift", source))))
  assert(!facts.has_errors)
  (source, facts)
end

fn sites(facts :: SwiftFileFacts, callee :: String) -> List<Int> do
  for (index, site) in List.enumerate(facts.calls) when site.callee.text == callee do
    index
  end
end

fn selected(facts :: SwiftFileFacts,
  callee :: String,
  style :: MessageStyle) -> List<SwiftMessageSkeleton> do
  for index in sites(facts, callee) do
    require(reconstruct_swift(facts, index, 0, style, None))
  end
end

fn assert_span(source :: Bytes, span :: SourceSpan, expected :: String) do
  let bytes = require(Bytes.slice(source, span.start_byte, span.end_byte - span.start_byte))
  assert_eq(require(Bytes.to_utf8(bytes)), expected)
  let prefix = require(Bytes.to_utf8(require(Bytes.slice(source, 0, span.start_byte))))
  let lines = String.split(prefix, "\n")
  assert_eq(span.line, List.length(lines))
  assert_eq(span.column, Bytes.length(Bytes.from_utf8(List.last(lines))) + 1)
  let end_prefix = require(Bytes.to_utf8(require(Bytes.slice(source, 0, span.end_byte))))
  let end_lines = String.split(end_prefix, "\n")
  assert_eq(span.end_line, List.length(end_lines))
  assert_eq(span.end_column, Bytes.length(Bytes.from_utf8(List.last(end_lines))) + 1)
end

test("Swift interpolation cooks ordinary, raw and multiline literals from native byte ranges") do
  let (source, facts) = fixture("interpolation")
  let results = selected(facts, "logger.info", TextMessage)
  assert_eq(List.length(results), 6)
  let plain = List.get(results, 0)
  assert_eq(plain.completeness, Full)
  assert_eq(plain.segments,
    [Lit("pré\norder "), HoleRef(0), Lit(" paid "), HoleRef(1), Lit(" 🚀")])
  let first = List.get(plain.holes, 0)
  assert_eq(first.expr, "order.id")
  assert_eq(first.origin, "interpolation")
  assert_span(source, first.span, "order.id")
  assert_span(source, List.get(plain.holes, 1).span, "cents")
  assert_eq(List.get(results, 1).segments, [Lit("raw \\(literal) "), HoleRef(0), Lit(" \nfin")])
  assert_eq(List.get(results, 2).segments, [Lit("α\n  "), HoleRef(0), Lit("\ndone again")])
  assert_eq(List.get(results, 3).segments, [Lit("raw\n "), HoleRef(0), Lit("\ndone")])
  assert_eq(List.get(results, 4).segments, [Lit("")])
  assert_eq(List.get(results, 5).segments, [Lit("a "), HoleRef(0), HoleRef(1), Lit(" z")])
end

test("os.Logger retains explicit privacy and marks possibly masked strings") do
  let (source, facts) = fixture("privacy")
  let result = List.head(selected(facts, "logger.info", OsLogger))
  let holes = result.holes
  assert_eq(List.map(holes, fn hole -> hole.privacy end),
    [Some(".private(mask: .hash)"), None, Some(".public"), None])
  assert_eq(List.map(holes, fn hole -> hole.may_mask end), [true, true, false, false])
  assert_eq(List.map(holes, fn hole -> hole.n end), [0, 1, 2, 3])
  assert_span(source, List.head(holes).span, "email")
  assert_eq(result.completeness, Full)
end

test("String(format:) binds typed arguments and escapes percent without executing Swift") do
  let (source, facts) = fixture("string_format")
  let results = selected(facts, "log.info", TextMessage)
  let first = List.head(results)
  assert_eq(first.segments,
    [
      Lit("took "),
      HoleRef(0),
      Lit(" ms for "),
      HoleRef(1),
      Lit(", "),
      HoleRef(2),
      Lit(" "),
      HoleRef(3),
      Lit(" "),
      HoleRef(4),
      Lit(" "),
      HoleRef(5),
      Lit(" "),
      HoleRef(6),
      Lit(" "),
      HoleRef(7),
      Lit(" 100%")
    ])
  assert_eq(List.map(first.holes, fn hole -> hole.type_hint end),
    [
      Some("float"),
      Some("string"),
      Some("int"),
      Some("int"),
      Some("float"),
      Some("float"),
      Some("string"),
      None
    ])
  assert_eq(List.get(first.holes, 7).class_hint, Some("hex"))
  assert_eq(List.get(first.holes, 7).origin, "format_arg")
  assert_span(source, List.get(first.holes, 7).span, "hex")
  assert_eq(List.map(List.get(results, 1).holes, fn hole -> hole.expr end),
    ["name", "count", "name"])
  assert_eq(List.get(results, 2).completeness, Opaque)
  assert_eq(List.get(results, 3).completeness, Opaque)
end

test("os_log and NSLog bind varargs through the selected printf style") do
  let (_, facts) = fixture("sink_printf")
  let result = List.head(selected(facts, "os_log", OsLogPrintf))
  assert_eq(result.segments,
    [Lit("order "), HoleRef(0), Lit(" paid "), HoleRef(1), Lit(", "), HoleRef(2), Lit(" and 100%")])
  assert_eq(List.map(result.holes, fn hole -> hole.expr end), ["id", "cents", "id"])
  assert_eq(List.map(result.holes, fn hole -> hole.privacy end),
    [Some(".public"), Some(".private"), Some(".private")])
  assert_eq(List.map(result.holes, fn hole -> hole.may_mask end), [false, true, true])
  let ns = List.head(selected(facts, "NSLog", Printf))
  assert_eq(ns.segments, [Lit("order "), HoleRef(0), Lit(" paid "), HoleRef(1)])
  assert_eq(List.map(ns.holes, fn hole -> hole.type_hint end), [Some("string"), Some("int")])
end

test("swift-log keeps literal dictionary keys and source spans for nested metadata values") do
  let (source, facts) = fixture("metadata")
  let result = List.head(selected(facts, "logger.info", SwiftLog))
  assert_eq(result.segments, [Lit("order "), HoleRef(0), Lit(" paid")])
  assert_eq(List.map(result.payload_keys, fn field -> field.key end), ["order_id", "café"])
  let cafe = List.get(result.payload_keys, 1)
  assert_eq(cafe.expr, "[\"nested\": \"\\(café)\"]")
  assert_span(source, cafe.span, cafe.expr)
  assert_span(source, cafe.key_span, "\"café\"")
end

test("wrapper frame substitutes its forwarded message and renumbers holes in source order") do
  let (source, facts) = fixture("wrapper")
  let forwarded = List.head(selected(facts, "logger.info", SwiftLog))
  let incoming = List.head(selected(facts, "MXLog.info", TextMessage))
  let parameter = List.get(forwarded.holes, 1)
  let frame = require(wrapper_frame(forwarded, parameter.span))
  let framed = apply_frame(incoming, frame)
  assert_eq(framed.segments, [Lit("["), HoleRef(0), Lit("] sync took "), HoleRef(1), Lit(" ms!")])
  assert_eq(List.map(framed.holes, fn hole -> hole.n end), [0, 1])
  assert_span(source, List.get(framed.holes, 0).span, "channel")
  assert_span(source, List.get(framed.holes, 1).span, "ms")
  assert_span(source, framed.call_span, "MXLog.info(\"sync took \\(ms) ms\")")
  let private_site = List.get(sites(facts, "logger.info"), 1)
  let private_log = require(reconstruct_swift(facts, private_site, 0, OsLogger, None))
  let private_frame = require(wrapper_frame(private_log, List.head(private_log.holes).span))
  let private_result = apply_frame(incoming, private_frame)
  assert_eq(private_result.segments, [Lit("forwarded "), HoleRef(0), Lit("!")])
  assert_eq(private_result.completeness, Partial)
  let masked = List.head(private_result.holes)
  assert_eq(masked.privacy, Some(".private"))
  assert(masked.may_mask)
  assert_span(source, masked.span, incoming.message_expr)
end

test("a resolved let, static let or enum raw value contributes only its static literal") do
  let (source, facts) = fixture("constants")
  let calls = sites(facts, "logger.info")
  let declarations = [0, 2, 6, 3]
  let message_indices = [0, 1, 3, 4]
  let expected = [
    [Lit("local ready")],
    [Lit("checkout started")],
    [Lit("checkout failed")],
    [HoleRef(0)]
  ]
  for (index, declaration) in List.enumerate(declarations) do
    let bound = require(constant_value(facts, declaration))
    assert(Option.is_some(bound))
    let site = List.get(calls, List.get(message_indices, index))
    let result = require(reconstruct_swift(facts, site, 0, TextMessage, bound))
    assert_eq(result.segments, List.get(expected, index))
    if index == 1 do
      assert_span(source, result.message_span, "Strings.started")
    end
  end
  let unresolved = require(reconstruct_swift(facts, List.get(calls, 1), 0, TextMessage, None))
  assert_eq(unresolved.completeness, Opaque)
end

test("dynamic messages stay opaque and stable text around opaque expressions stays partial") do
  let (source, facts) = fixture("opaque")
  let results = selected(facts, "logger.info", TextMessage)
  assert_eq(List.length(results), 9)
  for index in 0..6 do
    let result = List.get(results, index)
    assert_eq(result.completeness, Opaque)
    assert_eq(result.segments, [HoleRef(0)])
    let hole = List.head(result.holes)
    assert_eq(hole.origin, "opaque")
    assert_span(source, hole.span, hole.expr)
  end
  assert_eq(List.head(List.get(results, 5).holes).class_hint, Some("rest"))
  let partial = List.get(results, 6)
  assert_eq(partial.completeness, Partial)
  assert_eq(partial.segments, [Lit("details "), HoleRef(0), Lit(" end")])
  assert_eq(List.head(partial.holes).class_hint, Some("until"))
  let complex = List.get(results, 7)
  assert_eq(complex.segments, [Lit("call "), HoleRef(0), Lit(" done")])
  assert_span(source, List.head(complex.holes).span, "make(/* keep */ /[),]/, values)")
  let adjacent = List.get(results, 8)
  assert_eq(adjacent.completeness, Opaque)
  assert_eq(adjacent.segments, [HoleRef(0)])
  assert_span(source, List.head(adjacent.holes).span, adjacent.message_expr)
end

test("recovered source and legacy Swift facts take the opaque path") do
  let recovered = Bytes.from_utf8("logger.info(\"claimed\")\nlet _ = (")
  let facts = require(decode_file_facts("recovered.swift", require(scan_file("swift", recovered))))
  assert(facts.has_errors)
  assert_eq(List.head(selected(facts, "logger.info", TextMessage)).completeness, Opaque)
  let live = require(scan_file("swift", Bytes.from_utf8("logger.info(\"legacy\")")))
  let text = require(Bytes.to_utf8(live))
  let v1 = String.replace(String.replace(text,
      "\"extractor_version\":2",
      "\"extractor_version\":1"),
    ",\"swift\":{\"shape\":\"string\",\"interpolations\":[]}",
    "")
  assert_ne(text, v1)
  let legacy = require(decode_file_facts("legacy.swift", Bytes.from_utf8(v1)))
  let fallback = List.head(selected(legacy, "logger.info", TextMessage))
  assert_eq(fallback.completeness, Opaque)
  assert_eq(List.head(fallback.holes).expr, "\"legacy\"")
end

test("a Swift declaration named String blocks unqualified format reconstruction") do
  let source = Bytes.from_utf8("""
    func String(format: Swift.String, _ n: Int) -> Swift.String { remoteText(n) }
    logger.info(String(format: "claimed %d", count))
    logger.info(Swift.String(format: "number %d", count))
    """)
  let facts = require(decode_file_facts("shadow.swift", require(scan_file("swift", source))))
  assert(!facts.has_errors)
  let results = selected(facts, "logger.info", TextMessage)
  assert_eq(List.head(results).completeness, Opaque)
  assert_eq(List.get(results, 1).segments, [Lit("number "), HoleRef(0)])
end
