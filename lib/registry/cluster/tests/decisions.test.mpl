from RegistryCluster import admission_allowed, has_shape, valid_rec_seq, shape_job_spec, encode_pattern, decode_pattern
from MinerTokens import Token, TokenKind, render, tokenize
from Miner import first_route, new_miner, observe_restored, restore_cluster, sample_prefix
from Redact import guard_policy, scrub_scalar

fn checked<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      checked(result)
  end
end

test("only canonical positive UInt64 loader sequence decimals are accepted") do
  for seq in ["1", "9", "10000000000000000000", "9223372036854775808",
    "18446744073709551614", "18446744073709551615"] do
    assert(valid_rec_seq(seq))
  end
  for seq in ["", "0", "01", "-1", "+1", "1.0", "1e0", " 1", "1\n", "１",
    "18446744073709551616", "19999999999999999999", "100000000000000000000"] do
    assert(!valid_rec_seq(seq))
  end
end

test("successful empty tokenization is not a durable shape") do
  for body in ["", " \t\r\n", " 　", "  　\t"] do
    case tokenize(body) do
      Some(tokens) -> assert(!has_shape(List.length(tokens)))
      None -> assert(false)
    end
  end
  case tokenize("worker ready") do
    Some(tokens) -> assert(has_shape(List.length(tokens)))
    None -> assert(false)
  end
end

test("admission requires repetition and both independent rolling cap slots") do
  assert(!admission_allowed(1, true, 0, 0))
  assert(!admission_allowed(2, false, 0, 0))
  assert(!admission_allowed(4, false, 0, 0))
  assert(admission_allowed(2, true, 59, 499))
  assert(admission_allowed(4, true, 0, 0))
  assert(admission_allowed(5, false, 59, 499))
  assert(!admission_allowed(5, true, 60, 60))
  assert(!admission_allowed(5, true, 1, 500))
  assert(!admission_allowed(5, true, -1, 0))
  assert(!admission_allowed(5, true, 0, -1))
  assert(!admission_allowed(-1, true, 0, 0))
end

test("the shared persisted sample prefix uses UTF-8 bytes rather than characters") do
  let prefix = "unicode preview " <> String.repeat("é", 247)
  assert_eq(Bytes.length(Bytes.from_utf8(prefix)), 510)
  assert_eq(sample_prefix(prefix <> "🔔suffix"), prefix)
  assert_eq(sample_prefix(prefix <> "é" <> "suffix"), prefix <> "é")
end

test("the production job spec binds the cluster tuple with stable exact request bytes") do
  let spec = checked(Json.parse(shape_job_spec(3, "loader-proof", "drain-v1:1")))
  assert_eq(checked(Json.as_string(checked(Json.object_get(spec, "request_key")))),
    "shape:ddc77c2a060e86f2ce56e773375bc6f39003d315ed51d3297e29009c71574b53")
  assert_eq(checked(Json.as_string(checked(Json.object_get(spec, "worker")))), "structure.new-shape")
  assert_eq(checked(Json.as_string(checked(Json.object_get(spec, "queue")))), "structure")
  assert_eq(checked(Json.as_int(checked(Json.object_get(spec, "timeout_ms")))), 150000)
  assert_eq(checked(Json.as_int(checked(Json.object_get(spec, "max_attempts")))), 4)
  let args = checked(Json.object_get(spec, "args"))
  assert_eq(checked(Json.as_int(checked(Json.object_get(args, "project_id")))), 3)
  assert_eq(checked(Json.as_string(checked(Json.object_get(args, "service_name")))), "loader-proof")
  assert_eq(checked(Json.as_string(checked(Json.object_get(args, "signature")))), "drain-v1:1")
  let unique = checked(Json.object_get(spec, "unique"))
  let fields = checked(Json.object_get(unique, "fields"))
  let keys = checked(Json.object_get(unique, "keys"))
  assert_eq(checked(Json.array_length(fields)), 2)
  assert_eq(checked(Json.as_string(checked(Json.array_get(fields, 0)))), "worker")
  assert_eq(checked(Json.as_string(checked(Json.array_get(fields, 1)))), "args")
  assert_eq(checked(Json.array_length(keys)), 3)
  assert_eq(checked(Json.as_string(checked(Json.array_get(keys, 0)))), "project_id")
  assert_eq(checked(Json.as_string(checked(Json.array_get(keys, 1)))), "service_name")
  assert_eq(checked(Json.as_string(checked(Json.array_get(keys, 2)))), "signature")
  assert_eq(checked(Json.as_string(checked(Json.object_get(unique, "states")))), "incomplete")
  assert_eq(checked(Json.as_string(checked(Json.object_get(unique, "period_ms")))), "infinity")
  let a = checked(Json.parse(shape_job_spec(3, "a:b", "c")))
  let b = checked(Json.parse(shape_job_spec(3, "a", "b:c")))
  assert(checked(Json.as_string(checked(Json.object_get(a, "request_key"))))
    != checked(Json.as_string(checked(Json.object_get(b, "request_key")))))
end

test("persisted pattern codec preserves every tag and rejects unknown tags") do
  let kinds = [TokenKind.Literal, TokenKind.Number, TokenKind.Uuid, TokenKind.Hex,
    TokenKind.Identifier, TokenKind.Ip, TokenKind.Time, TokenKind.Quoted,
    TokenKind.JsonValue, TokenKind.Wildcard, TokenKind.Span]
  let names = ["literal", "number", "uuid", "hex", "identifier", "ip", "time", "quoted",
    "json", "wildcard", "span"]
  let tokens = for i in 0..List.length(kinds) do
    Token { kind: List.get(kinds, i), text: "value", space_before: i > 0 }
  end
  let encoded = encode_pattern(tokens)
  let stored = checked(Json.object_get(checked(Json.parse(encoded)), "tokens"))
  let decoded = checked(decode_pattern(encoded))
  assert_eq(List.length(decoded), List.length(kinds))
  for i in 0..List.length(kinds) do
    let item = List.get(decoded, i)
    assert(item.kind == List.get(kinds, i))
    assert_eq(item.text, "value")
    assert(item.space_before == (i > 0))
    assert_eq(checked(Json.as_string(checked(Json.object_get(checked(Json.array_get(stored, i)), "kind")))),
      List.get(names, i))
  end
  let legacy = """{"tokens":[{"kind":"literal","text":"req_18452","space_before":false}]}"""
  let upgraded = List.head(checked(decode_pattern(legacy)))
  assert(upgraded.kind == TokenKind.Identifier)
  assert_eq(upgraded.text, "req_")
  case decode_pattern("""{"tokens":[{"kind":"future","text":"x","space_before":false}]}""") do
    Err(message) -> assert_eq(message, "unknown registry Drain token")
    Ok(_) -> assert(false)
  end
end

fn scrubbed_tokens(body :: String) -> List<Token> do
  let scrubbed = checked(scrub_scalar(body, "", false, guard_policy()))
  assert_eq(scrubbed, body)
  case tokenize(scrubbed) do
    Some(tokens) -> tokens
    None ->
      assert(false)
      []
  end
end

test("restored identifier head is eligible but one word cannot justify terminal refinement") do
  let legacy = """{"tokens":[{"kind":"literal","text":"req_18452","space_before":false},{"kind":"literal","text":"worker","space_before":true},{"kind":"literal","text":"ready","space_before":true}]}"""
  let stored = checked(decode_pattern(legacy))
  let fresh = scrubbed_tokens("req_92abc worker sustained")
  assert_eq(first_route(stored), "identifier:req_")
  assert_eq(first_route(fresh), first_route(stored))
  assert_eq(render(stored), "<*> worker ready")
  assert_eq(render(fresh), "<*> worker sustained")
  let state = restore_cluster(new_miner(), "", stored)
  let (state, split) = observe_restored(state, "", fresh)
  assert_eq(split.id, 2)
  assert_eq(render(split.tokens), "<*> worker sustained")
  let (state, repeated) = observe_restored(state, "", scrubbed_tokens("req_87192 worker sustained"))
  assert_eq(repeated.id, split.id)
  assert_eq(repeated.count, 2)
  let (_, original) = observe_restored(state, "", scrubbed_tokens("req_87192 worker ready"))
  assert_eq(original.id, 1)
  assert_eq(original.count, 2)
  assert_eq(render(original.tokens), "<*> worker ready")
end

test("restored identifier head refines a final slot only with two literal anchors") do
  let legacy = """{"tokens":[{"kind":"literal","text":"req_18452","space_before":false},{"kind":"literal","text":"worker","space_before":true},{"kind":"literal","text":"node","space_before":true},{"kind":"literal","text":"ready","space_before":true}]}"""
  let stored = checked(decode_pattern(legacy))
  let fresh = scrubbed_tokens("req_92abc worker node sustained")
  assert_eq(first_route(stored), "identifier:req_")
  assert_eq(first_route(fresh), first_route(stored))
  assert_eq(render(stored), "<*> worker node ready")
  assert_eq(render(fresh), "<*> worker node sustained")
  let state = restore_cluster(new_miner(), "", stored)
  let (_, refined) = observe_restored(state, "", fresh)
  assert_eq(refined.id, 1)
  assert_eq(refined.count, 2)
  assert_eq(render(refined.tokens), "<*> worker node <*>")
  assert(List.head(refined.tokens).kind == TokenKind.Identifier)
  assert_eq(List.head(refined.tokens).text, "req_")
  assert(List.last(refined.tokens).kind == TokenKind.Wildcard)
  let persisted = checked(decode_pattern(encode_pattern(refined.tokens)))
  let restored = restore_cluster(new_miner(), "", persisted)
  let (_, matched) = observe_restored(restored, "", scrubbed_tokens("req_87192 worker node delayed"))
  assert_eq(matched.id, 1)
  assert_eq(matched.count, 2)
  assert_eq(render(matched.tokens), "<*> worker node <*>")
end
