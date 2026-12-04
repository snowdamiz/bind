from LogsInput import decode_resolved_logs_query, resolve_logs_ir_query
from Logs import LogFilter

test("resolved logs wire retains exact decimal UInt64 cursor and nanosecond bounds") do
  let query = decode_resolved_logs_query("""
{"kind":"logs","from_ns":"1795701600000000001","until_ns":"1795701600000000003","filters":[{"field":"template_id","op":"in","value":["18446744073709551615"]}],"limit":50,"page_after":{"ts_ns":"1795701600000000002","rec_seq":"18446744073709551615"}}
""")
  case query do
    Ok(resolved) ->
      assert_eq(resolved.from_ns, 1795701600000000001)
      assert_eq(resolved.until_ns, 1795701600000000003)
      assert_eq(resolved.limit, 50)
      case resolved.page_after do
        Some(cursor) ->
          assert_eq(cursor.ts_ns, 1795701600000000002)
          assert_eq(U64.to_string(cursor.rec_seq), "18446744073709551615")
        None -> assert(false)
      end
      case resolved.filters do
        [LogFilter.TemplateIn(ids)] -> assert_eq(List.map(ids, fn id -> U64.to_string(id) end), ["18446744073709551615"])
        _ -> assert(false)
      end
    Err(_) -> assert(false)
  end
end

test("ordinary resolved query defaults to a complete history page") do
  let query = decode_resolved_logs_query("""
{"kind":"logs","from_ns":"10","until_ns":"20"}
""")
  case query do
    Ok(resolved) ->
      assert_eq(resolved.limit, 100)
      assert_eq(List.length(resolved.filters), 0)
      assert_eq(Option.is_none(resolved.page_after), true)
      assert_eq(Option.is_none(resolved.text), true)
    Err(_) -> assert(false)
  end
end

test("relative logs IR resolves from supplied clock") do
  let query = resolve_logs_ir_query("""
{"kind":"logs","source":{"scope":"project"},"time":{"range":"24h"}}
""", 1795701600000000000)
  case query do
    Ok(resolved) ->
      assert_eq(resolved.from_ns, 1795615200000000000)
      assert_eq(resolved.until_ns, 1795701600000000000)
    Err(_) -> assert(false)
  end
end

test("absolute logs IR retains nanoseconds and zone offsets") do
  let query = resolve_logs_ir_query("""
{"kind":"logs","time":{"from":"2026-01-01T01:00:00.000000001+01:00","until":"2026-01-01T00:00:00.000000003Z"}}
""", 0)
  case query do
    Ok(resolved) ->
      assert_eq(resolved.from_ns, 1767225600000000001)
      assert_eq(resolved.until_ns, 1767225600000000003)
    Err(_) -> assert(false)
  end
end

test("logs IR resolved time supports a keyset cursor") do
  let query = resolve_logs_ir_query("""
{"kind":"logs","time":{"from_ns":"1795701600000000001","until_ns":"1795701600000000003"},"page_after":{"ts_ns":"1795701600000000002","rec_seq":"103"}}
""", 0)
  case query do
    Ok(resolved) ->
      assert_eq(resolved.from_ns, 1795701600000000001)
      case resolved.page_after do
        Some(cursor) -> assert_eq(U64.to_string(cursor.rec_seq), "103")
        None -> assert(false)
      end
    Err(_) -> assert(false)
  end
end
