from RecordJson import JsonValue, parse_json_value
from RouteKeys import object_shape_signature, sdk_arity_matches, sdk_literal_hash

test("SDK arity requires exactly one more literal part on the whole Int domain") do
  let maximum = 9223372036854775807
  let minimum = -9223372036854775807 - 1
  for (parts, args, expected) in [
    (0, 0, false), (1, 0, true), (2, 1, true), (3, 2, true),
    (2, 0, false), (2, 2, false), (-1, 0, false), (1, -1, false),
    (minimum, maximum, false), (maximum, minimum, false),
    (maximum, maximum - 1, true), (maximum, maximum, false)
  ] do
    assert_eq(sdk_arity_matches(parts, args), expected)
  end
end

test("SDK keys retain the FNV-1a wire hash and Unicode literal boundaries") do
  # Golden FNV-1a 64 vectors over compact UTF-8 JSON literal arrays.
  for (parts, expected) in [
    ([], "09612b07b5ecb5a5"),
    ([""], "eec16066295540f9"),
    (["order ", " paid"], "5035dbe206a3b677"),
    (["☃/\n\0\"", "", "🧾"], "0ee35d508964edba"),
    (["a", "bc"], "3abad4542100df77"),
    (["ab", "c"], "535e36f0108fb217"),
    (["", "x"], "b497f5429b57ce55"),
    (["x", ""], "0c3311b3bdb725bd"),
    (["a,b"], "096559860dd12a88"),
    (["a", "b"], "aec547ab721fa7a8"),
    (["é", "🧾"], "e6319a2be9cfb75d"),
    (["é🧾", ""], "46638d43d71ea4d5"),
    (["é", "🧾"], "726b6b03f31a16a5")
  ] do
    assert_eq(sdk_literal_hash(parts), expected)
  end
end

fn signature(document :: String) -> String!String do
  case parse_json_value(document)? do
    JsonObject(members) -> Ok(object_shape_signature(members))
    _ -> Err("expected object for signature")
  end
end

test("object signatures retain canonical SHA keys and last-visible-member semantics") do
  let expected = "2f65770dcaaab73cd52c0e2233209782dc2a98d14c910bf4b9bcfd7a3e9c2616"
  for document in [
    """{"message":"order 9","ctx":{"code":12}}""",
    """{"ctx":{"code":null},"message":"different"}""",
    """{"message":"order 9","ctx":{"obsolete":true},"ctx":{"code":12}}""",
    """{"message":"order 9","ctx":{"code":{"obsolete":true},"code":12}}"""
  ] do
    assert_eq(signature(document), Ok(expected))
  end
  # Flat dotted keys, extra descendants and arrays are distinct from objects.
  assert_eq(signature("""{"ctx.code":12,"message":"order 9"}"""),
    Ok("f14ccdc621156ca86bb7ba66a5ed5cc39a718633219526ab50806927826124cb"))
  assert_eq(signature("""{"ctx":{"code":12,"extra":true},"message":"order 9"}"""),
    Ok("988ec6b8e1c390a2e890efd1569f9159a0414fae708a6e5ef8b9983cceef79ba"))
  assert_eq(signature("""{"ctx":[{"code":12}],"message":"order 9"}"""),
    Ok("b75d006061e087ab6db1a1758804a12eb21316aea7fff61e54f624cb2cf3de8d"))
  assert_eq(signature("""{"message":"order 9","ctx":{"code":12},"ctx":null}"""),
    Ok("b75d006061e087ab6db1a1758804a12eb21316aea7fff61e54f624cb2cf3de8d"))
  assert_eq(signature("{}"),
    Ok("4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"))
end

test("object paths use raw-key lexical order, with parent before descendants") do
  assert_eq(signature("""{"b":1,"a":{"z":1}}"""),
    Ok("73583fea2408543d4537fa644b31c8ed6bf8831734bf836e29a8123a6316eb5a"))
  assert_eq(signature("{\"🧾\":0,\"é\":0,\"a\\\"\":0,\"a\":{\"z\":0}}"),
    Ok("a6fb696c8ca213e8644d49ec16d10b92f6b719ea71640f1510c12f618bd84d05"))
end

test("wide objects hash one canonical path per visible key") do
  let members = for i in 0..4000 do
    ("k#{i}", JsonNumber("1"))
  end
  let expected = "0c53c14ccb92f427975ffb623ce86134bad57792cf7bbcb79d268b45f8e25526"
  let wide = [("parent", JsonObject(members))]
  let reversed = [("parent", JsonObject(List.reverse(members)))]
  let repeated = [("parent", JsonNull),
    ("parent", JsonObject([("k0", JsonObject([("obsolete", JsonBool(true))]))]
      ++ List.reverse(members) ++ [("k3999", JsonNull)]))]
  assert_eq(object_shape_signature(wide), expected)
  assert_eq(object_shape_signature(reversed), expected)
  assert_eq(object_shape_signature(repeated), expected)
end
