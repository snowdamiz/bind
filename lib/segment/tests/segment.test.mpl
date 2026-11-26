from Bindings.Codec import zstd_encode, zstd_decode
from Record import RawRecord, decode_segment_record, encode_record
from Segment import (
  SegmentBatch,
  RejectCounts,
  RecordDisposition,
  DecodedSegment,
  SegmentDecodeError,
  encode_segment,
  decode_segment,
  stream_prefix,
  object_key
)
from SegmentBilling import billable_bytes

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn require_segment(input :: Bytes) -> DecodedSegment do
  case decode_segment(input) do
    Ok(segment) -> segment
    Err(InvalidCompression(message)) -> panic(message)
    Err(InvalidSegment(message)) -> panic(message)
  end
end

fn assert_invalid_segment(payload :: String) do
  case decode_segment(require(zstd_encode(Bytes.from_utf8(payload)))) do
    Err(InvalidSegment(_)) -> assert(true)
    _ -> assert(false)
  end
end

fn assert_invalid_compression(payload :: Bytes) do
  case decode_segment(payload) do
    Err(InvalidCompression(_)) -> assert(true)
    _ -> assert(false)
  end
end

fn row(project_id :: Int, body :: String) -> String do
  let identity = "{\"project_id\":#{project_id},"
  identity
    <> """"env":"prod","service":"svc","release":"r1","ts":1,"observed_ts":2,"severity":3,"attrs":{},"""
    <> "\"body\":"
    <> body
    <> "}"
end

fn record(project_id :: Int, body :: String) -> RawRecord do
  require(decode_segment_record(row(project_id, body)))
end

fn batch(project_id :: Int, batch_id :: String, records :: List<RawRecord>) -> SegmentBatch do
  SegmentBatch { project_id: project_id, batch_id: batch_id, records: records }
end

fn rejections(unknown_key :: Int,
  rate_limit :: Int,
  quota :: Int,
  oversize :: Int) -> RejectCounts do
  RejectCounts {
    unknown_key: unknown_key,
    rate_limit: rate_limit,
    quota: quota,
    oversize: oversize
  }
end

fn inflated(payload :: Bytes) -> String do
  require(Bytes.to_utf8(require(zstd_decode(payload, 16777216))))
end

fn two_rows() -> Bytes do
  let first = record(7, "\"first\"")
  let second = record(7, "{\"total\":100,\"unit\":\"USD\"}")
  require(encode_segment(99, false, [batch(7, "request", [first, second])], []))
end

test("writes canonical NDJSON, preserving duplicate batch copies and batch order") do
  let first = record(42, "\"first\\nline\"")
  let second = record(7, "{\"message\":\"α \\uD83D\\uDE00\",\"quantity\":18446744073709551615}")
  let third = record(42, "\"retry\"")
  let batches = [batch(42, "same", [first]), batch(7, "same", [second]), batch(42, "same", [third])]
  let rejected = [(Some(42), rejections(0, 2, 3, 4)), (None, rejections(1, 0, 0, 0))]
  let wire = require(encode_segment(1700000000000000001, false, batches, rejected))
  let reordered = require(encode_segment(1700000000000000001,
    false,
    batches,
    List.reverse(rejected)))
  assert_eq(Bytes.to_hex(wire), Bytes.to_hex(reordered))
  let lines = String.split(inflated(wire), "\n")
  let trailer = """{"_segment":{"version":1,"flush_time_ns":1700000000000000001,"closed":false,"rows":3,"billable_bytes":600,"batches":[{"project_id":42,"batch_id":"same","rows":1,"billable_bytes":200},{"project_id":7,"batch_id":"same","rows":1,"billable_bytes":200},{"project_id":42,"batch_id":"same","rows":1,"billable_bytes":200}],"counts":[{"project_id":null,"accepted":0,"unknown_key":1,"rate_limit":0,"quota":0,"oversize":0},{"project_id":7,"accepted":1,"unknown_key":0,"rate_limit":0,"quota":0,"oversize":0},{"project_id":42,"accepted":2,"unknown_key":0,"rate_limit":2,"quota":3,"oversize":4}]}}"""
  assert_eq(lines,
    [
      require(encode_record(first)),
      require(encode_record(second)),
      require(encode_record(third)),
      trailer,
      ""
    ])
  let segment = require_segment(wire)
  assert_eq(segment.flush_time_ns, 1700000000000000001)
  assert_eq(segment.rows, 3)
  assert_eq(segment.billable_bytes, 600)
  assert(not segment.closed)
  assert_eq(List.length(segment.counts), 3)
  assert_eq(List.get(segment.counts, 0).project_id, None)
  assert_eq(List.get(segment.counts, 0).rejected.unknown_key, 1)
  assert_eq(List.get(segment.counts, 2).accepted, 2)
  assert_eq(List.get(segment.counts, 2).rejected.oversize, 4)
  for index in 0..3 do
    let item = List.get(segment.batches, index)
    let row = List.head(item.records)
    assert_eq(item.position, index)
    assert_eq(item.first_record_index, index)
    assert_eq(item.batch_id, "same")
    assert_eq(item.billable_bytes, 200)
    assert_eq(row.index, index)
    case row.disposition do
      ValidRecord(value) ->
        assert_eq(require(encode_record(value)), List.get(lines, index))
      _ -> assert(false)
    end
  end
end

test("represents heartbeats, rejection-only flushes, closed flushes and empty accepted batches") do
  let heartbeat = require(encode_segment(11, false, [], []))
  assert_eq(inflated(heartbeat),
    """{"_segment":{"version":1,"flush_time_ns":11,"closed":false,"rows":0,"billable_bytes":0,"batches":[],"counts":[]}}"""
      <> "\n")
  let empty = require_segment(heartbeat)
  assert_eq(empty.rows, 0)
  assert_eq(List.length(empty.batches), 0)
  let rejected = [(Some(42), rejections(0, 1, 2, 3))]
  let counts_only = require_segment(require(encode_segment(12, false, [], rejected)))
  assert_eq(List.head(counts_only.counts).accepted, 0)
  assert_eq(List.head(counts_only.counts).rejected.quota, 2)
  let closed = require_segment(require(encode_segment(13,
    true,
    [batch(42, "all-dropped", [])],
    [])))
  assert(closed.closed)
  assert_eq(closed.rows, 0)
  assert_eq(closed.billable_bytes, 0)
  assert_eq(List.head(closed.counts).accepted, 1)
  assert_eq(List.head(closed.batches).batch_id, "all-dropped")
  let final_rows = require_segment(require(encode_segment(14,
    true,
    [batch(42, "last", [record(42, "null")])],
    [])))
  assert(final_rows.closed)
  assert_eq(final_rows.rows, 1)
end

test("measures scrubbed UTF-8 body, attrs and edge fields and applies the floor") do
  let text = String.repeat("é", 110)
  let base = row(7, Json.encode_string(text))
  let large = String.replace(base,
    "\"attrs\":{}",
    """"attrs":{"α":"🌱"},"edge":{"template":"ignored","parser_version":2,"fields":{"x":true}}""")
  let value = require(decode_segment_record(large))
  assert_eq(require(billable_bytes(value)), 236)
  let segment = require_segment(require(encode_segment(1, false, [batch(7, "large", [value])], [])))
  assert_eq(segment.billable_bytes, 236)
  assert_eq(require(billable_bytes(record(7, "null"))), 200)
  let template = "\"tpl\":{\"strings\":[\"#{text}\"],\"args\":[]}"
  let no_body = String.replace(row(7, "null"), "\"body\":null", template)
  let both = String.replace(row(7, "null"), "\"body\":null", "\"body\":null," <> template)
  assert_eq(require(billable_bytes(require(decode_segment_record(no_body)))), 246)
  assert_eq(require(billable_bytes(require(decode_segment_record(both)))), 200)
  let object_body = record(7, "{ \"v\": \"#{text}\" }")
  assert_eq(require(billable_bytes(object_body)), 228)
end

test("retains malformed JSON and wrong-project rows without renumbering later rows") do
  let lines = String.split(inflated(two_rows()), "\n")
  let wrong_project = require(encode_record(record(8, "\"other tenant\"")))
  for bad in ["{broken", "", wrong_project, "{\"severity\":25}"] do
    let text = String.join([bad, List.get(lines, 1), List.get(lines, 2), ""], "\n")
    let decoded = require_segment(require(zstd_encode(Bytes.from_utf8(text))))
    assert_eq(decoded.rows, 2)
    let batch = List.head(decoded.batches)
    assert_eq(batch.batch_id, "request")
    let damaged = List.head(batch.records)
    assert_eq(damaged.index, 0)
    case damaged.disposition do
      BadRecord(raw, reason) ->
        assert_eq(Bytes.to_hex(raw), Bytes.to_hex(Bytes.from_utf8(bad)))
        assert(reason != "")
      _ -> assert(false)
    end
    let surviving = List.get(batch.records, 1)
    assert_eq(surviving.index, 1)
    case surviving.disposition do
      ValidRecord(value) -> assert_eq(require(encode_record(value)), List.get(lines, 1))
      _ -> assert(false)
    end
  end
end

test("preserves the exact bytes of a row containing invalid UTF-8") do
  let lines = String.split(inflated(two_rows()), "\n")
  let bad = require(Bytes.from_hex("ff80"))
  let suffix = Bytes.from_utf8(String.join(["", List.get(lines, 1), List.get(lines, 2), ""], "\n"))
  let payload = require(Bytes.concat(bad, suffix))
  let segment = require_segment(require(zstd_encode(payload)))
  let records = List.head(segment.batches).records
  assert_eq(List.length(records), 2)
  case List.head(records).disposition do
    BadRecord(raw, reason) ->
      assert_eq(Bytes.to_hex(raw), "ff80")
      assert_eq(reason, "invalid utf-8")
    _ -> assert(false)
  end
  assert_eq(List.get(records, 1).index, 1)
end

test("keeps later batch identity and original positions after damage to a high-byte row") do
  let large = record(7, Json.encode_string(String.repeat("a", 333)))
  let small = record(7, "null")
  let batches = [batch(7, "same", [large, small]), batch(7, "same", [small])]
  let wire = inflated(require(encode_segment(99, false, batches, [])))
  let lines = String.split(wire, "\n")
  let payload = String.join(["{bad"] ++ List.drop(lines, 1), "\n")
  let decoded = require_segment(require(zstd_encode(Bytes.from_utf8(payload))))
  let second = List.get(decoded.batches, 1)
  assert_eq(List.head(decoded.batches).billable_bytes, 533)
  assert_eq(decoded.billable_bytes, 733)
  assert_eq(second.project_id, 7)
  assert_eq(second.batch_id, "same")
  assert_eq(second.position, 1)
  assert_eq(second.first_record_index, 2)
  assert_eq(List.head(second.records).index, 2)
end

test("rejects absent, misplaced, duplicate, unsupported and incomplete trailers") do
  let payload = inflated(two_rows())
  let lines = String.split(payload, "\n")
  let first = List.head(lines)
  let last = List.get(lines, 2)
  assert_invalid_segment("")
  assert_invalid_segment(first <> "\n")
  assert_invalid_segment(payload <> "\n")
  assert_invalid_segment(String.trim(payload))
  assert_invalid_segment(String.replace(payload, "\"version\":1", "\"version\":2"))
  assert_invalid_segment(String.replace(payload, "\"closed\":false,", ""))
  assert_invalid_segment(String.replace(payload,
    "\"closed\":false",
    "\"closed\":false,\"closed\":false"))
  assert_invalid_segment(String.join([last, first, last, ""], "\n"))
  assert_invalid_segment(String.join(["{\"_segment\":", first, last, ""], "\n"))
  let noncanonical = String.replace(last, "\"_segment\"", "\"\\u005fsegment\" ")
  assert_invalid_segment(String.join([noncanonical, first, last, ""], "\n"))
end

test("rejects inconsistent row, batch, project and billing totals") do
  let payload = inflated(two_rows())
  let lines = String.split(payload, "\n")
  let valid_trailer = List.get(lines, 2)
  for substitution in [
    ("\"rows\":2,\"billable_bytes\":400,\"batches\"",
      "\"rows\":1,\"billable_bytes\":400,\"batches\""),
    ("\"batch_id\":\"request\",\"rows\":2", "\"batch_id\":\"request\",\"rows\":1"),
    ("\"batch_id\":\"request\",\"rows\":2", "\"batch_id\":\"request\",\"rows\":3"),
    ("\"accepted\":1", "\"accepted\":0"),
    ("\"accepted\":1", "\"accepted\":2"),
    ("\"project_id\":7,\"accepted\":1", "\"project_id\":8,\"accepted\":1"),
    ("\"project_id\":7,\"accepted\":1", "\"project_id\":null,\"accepted\":1"),
    ("\"oversize\":0", "\"oversize\":-1"),
    ("\"rate_limit\":0", "\"rate_limit\":9223372036854775808"),
    ("400", "401"),
    ("400", "399"),
    ("\"billable_bytes\":400,\"batches\"", "\"billable_bytes\":9223372036854775807,\"batches\""),
    ("[{\"project_id\":7,\"accepted\":1,\"unknown_key\":0,\"rate_limit\":0,\"quota\":0,\"oversize\":0}]",
      "[]")
  ] do
    let (from, to) = substitution
    let changed = String.replace(valid_trailer, from, to)
    assert(changed != valid_trailer)
    assert_invalid_segment(String.join([List.get(lines, 0), List.get(lines, 1), changed, ""], "\n"))
  end
  let understated = String.replace(valid_trailer, "400", "399")
  assert_invalid_segment(String.join(["{bad", List.get(lines, 1), understated, ""], "\n"))
  let impossible = String.replace(valid_trailer, "400", "9223372036854775807")
  assert_invalid_segment(String.join(["{bad", List.get(lines, 1), impossible, ""], "\n"))
end

test("never returns records for corrupt, truncated or oversized compression") do
  let valid = two_rows()
  let truncated = require(Bytes.slice(valid, 0, Bytes.length(valid) - 1))
  assert_invalid_compression(Bytes.empty())
  assert_invalid_compression(truncated)
  assert_invalid_compression(require(Bytes.concat(valid, Bytes.from_utf8("trailing garbage"))))
  assert_invalid_compression(require(Bytes.concat(valid, truncated)))
  let half = require(zstd_encode(Bytes.from_utf8(String.repeat("A", 8388608))))
  let more = require(zstd_encode(Bytes.from_utf8("x")))
  assert_invalid_compression(require(Bytes.concat(require(Bytes.concat(half, half)), more)))
end

test("refuses contradictory encoder inputs") do
  let valid = [batch(7, "ok", [record(7, "\"abc\"")])]
  assert(Result.is_err(encode_segment(-1, false, valid, [])))
  assert(Result.is_err(encode_segment(1, false, [batch(0, "bad-project", [])], [])))
  assert(Result.is_err(encode_segment(1, false, [batch(7, "", [])], [])))
  assert(Result.is_err(encode_segment(1,
    false,
    [batch(7, "wrong-project", [record(8, "true")])],
    [])))
  assert(Result.is_err(encode_segment(1, false, valid, [(Some(0), rejections(0, 0, 0, 1))])))
  assert(Result.is_err(encode_segment(1, false, valid, [(Some(7), rejections(0, 0, 0, -1))])))
  let same = (None, rejections(1, 0, 0, 0))
  assert(Result.is_err(encode_segment(1, false, valid, [same, same])))
end

test("formats prefix and preserves lexical order through decimal transitions and the Int limit") do
  assert_eq(require(stream_prefix(12, "gw", "boot")), "segments/12/gw/boot/")
  let first = require(object_key(12, "gw", "boot", 0))
  assert_eq(first, "segments/12/gw/boot/0000000000000000000.ndjson.zst")
  let keys = for index in [
    0,
    8,
    9,
    10,
    99,
    100,
    999999999999999999,
    1000000000000000000,
    9223372036854775807
  ] do
    require(object_key(12, "gw", "boot", index))
  end
  for index in 1..List.length(keys) do
    assert(List.get(keys, index - 1) < List.get(keys, index))
  end
  assert(Result.is_err(object_key(12, "gw", "boot", -1)))
  assert(Result.is_err(stream_prefix(-1, "gw", "boot")))
  assert(Result.is_err(stream_prefix(12, "gw/extra", "boot")))
  assert(Result.is_err(stream_prefix(12, "gw", "")))
  assert(Result.is_err(stream_prefix(12, "gw", "..")))
end
