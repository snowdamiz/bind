from ObjectStore import ObjectStore, WriteCondition, validate_store_configuration, object_path, valid_metadata, conditional_header
from Listing import parse_list_page, acknowledged_key_visible, terminal_page
from SigV4 import SigningHeader, SigningScope, QueryParameter, uri_encode, canonical_query
from StreamFence import signed_metadata, slot_metadata

# Only in-memory fixture values: none of these tests opens a store, signs a
# request or sends HTTP. The invalid domain below is never contacted.
fn fixture_store() -> ObjectStore do
  ObjectStore {
    origin: "",
    scope: SigningScope { host: "fixture.invalid", region: "test", access_key: "FIXTURE" },
    bucket_path: "/fixture",
    client: 0
  }
end

fn expect_configuration(result :: Result<(), String>, expected :: String) do
  case result do
    Ok(_) -> assert_eq(expected, "")
    Err(reason) ->
      assert(expected != "")
      assert_eq(reason, expected)
  end
end

test("Store configuration preserves TLS, host and signing alphabet preconditions before client allocation") do
  expect_configuration(validate_store_configuration("fixture.invalid:443", "fixture", "test", "FIXTURE-01", true), "")
  expect_configuration(validate_store_configuration("127.0.0.1:9000", "fixture", "test", "FIXTURE", false), "")
  expect_configuration(validate_store_configuration("fixture.invalid", "fixture", "test", "FIXTURE", false),
    "plaintext object store requires a loopback endpoint")
  for host in ["", ":", "Fixture.invalid", "fixture café", "fixture/path"] do
    expect_configuration(validate_store_configuration(host, "fixture", "test", "FIXTURE", true),
      "invalid object store host")
  end
  for bucket in ["", ".", "..", "two buckets", "folder/bucket", "café"] do
    expect_configuration(validate_store_configuration("fixture.invalid", bucket, "test", "FIXTURE", true),
      "invalid object store bucket")
  end
  for (region, access) in [("", "FIXTURE"), ("test", ""), ("two regions", "FIXTURE"), ("test", "two words")] do
    expect_configuration(validate_store_configuration("fixture.invalid", "fixture", region, access, true),
      "invalid object store signing configuration")
  end
  # Multiple invalid fields retain their original error precedence.
  expect_configuration(validate_store_configuration("", "", "", "", false), "invalid object store host")
  expect_configuration(validate_store_configuration("fixture.invalid", "", "", "", false),
    "plaintext object store requires a loopback endpoint")
end

test("Object paths preserve literal UTF-8 keys with byte bounds and reject whole dot components") do
  let store = fixture_store()
  assert_eq(object_path(store, "a b//café+%2F"), Ok("/fixture/a b//café+%2F"))
  assert_eq(object_path(store, ".hidden/..note/..."), Ok("/fixture/.hidden/..note/..."))
  assert_eq(object_path(store, "a"), Ok("/fixture/a"))
  let limit = String.repeat("a", 1024)
  assert_eq(object_path(store, limit), Ok("/fixture/" <> limit))
  let unicode_limit = String.repeat("é", 512)
  assert_eq(object_path(store, unicode_limit), Ok("/fixture/" <> unicode_limit))
  for key in ["", limit <> "a", unicode_limit <> "a"] do
    assert_eq(object_path(store, key), Err("invalid object key length"))
  end
  for key in [".", "..", "./a", "a/./b", "a/../b", "a/.", "a/.."] do
    assert_eq(object_path(store, key), Err("object key contains a dot segment"))
  end
end

fn metadata_header(name :: String, value :: String) -> SigningHeader do
  SigningHeader { name: name, value: value }
end

test("Metadata accepts only unique nonempty lower-case x-amz-meta names and unreserved nonempty values") do
  let first = metadata_header("x-amz-meta-name", "Ab09-._~")
  let second = metadata_header("x-amz-meta-other", "another")
  assert(valid_metadata([], []))
  assert(valid_metadata([], [first.name, first.name]))
  assert(valid_metadata([first], []))
  assert(valid_metadata([first, second], ["x-amz-meta-prior"]))
  assert(valid_metadata([second, first], ["x-amz-meta-prior", "x-amz-meta-prior"]))
  assert(!valid_metadata([first, first], []))
  assert(!valid_metadata([first, metadata_header(first.name, "different")], []))
  assert(!valid_metadata([first, second, first], []))
  assert(!valid_metadata([first], [first.name]))
  assert(!valid_metadata([first, second], ["x-amz-meta-prior", second.name]))
  for name in ["", "name", "x-amz-meta-", "X-amz-meta-name", "x-amz-meta-Name",
    "x-amz-meta-two names", "x-amz-meta-a/b", "x-amz-meta-café"] do
    assert(!valid_metadata([metadata_header(name, "value")], []))
    assert(!valid_metadata([first, metadata_header(name, "value")], []))
  end
  for value in ["", "two words", "a/b", "a+b", "a%20b", "café"] do
    assert(!valid_metadata([first, metadata_header(second.name, value)], []))
  end
end

fn expect_conditional_header(condition :: WriteCondition, name :: String, value :: String) do
  case conditional_header(condition) do
    Ok(header) ->
      assert_eq(header.name, name)
      assert_eq(header.value, value)
    Err(_) -> assert(false)
  end
end

test("Conditional requests select the exact create-only or quoted match header") do
  expect_conditional_header(WriteCondition.CreateOnly, "if-none-match", "*")
  expect_conditional_header(WriteCondition.MatchETag("\"a\""), "if-match", "\"a\"")
  expect_conditional_header(WriteCondition.MatchETag("\"Ab09-._~\""), "if-match", "\"Ab09-._~\"")
  for tag in ["", "plain", "\"\"", "\"open", "close\"", "\"two words\"", "\"a/b\"", "\"café\""] do
    case conditional_header(WriteCondition.MatchETag(tag)) do
      Ok(_) -> assert(false)
      Err(reason) -> assert_eq(reason, "invalid object ETag")
    end
  end
end

test("URI encoding uses the precise pass-through alphabet and query sorting keeps identical entries") do
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  assert_eq(uri_encode(alphabet, false), alphabet)
  assert_eq(uri_encode(alphabet <> "/", true), alphabet <> "/")
  assert_eq(uri_encode(" /+%é", false), "%20%2F%2B%25%C3%A9")
  let parameters = [
    QueryParameter { name: "aa", value: "end" },
    QueryParameter { name: "a", value: "z" },
    QueryParameter { name: "a", value: "a" },
    QueryParameter { name: "a", value: "a" },
    QueryParameter { name: "", value: "" }
  ]
  assert_eq(canonical_query(parameters), "=&a=a&a=a&a=z&aa=end")
end

fn xml_page(encoding :: String, truncation :: String, count :: String, contents :: String) -> String do
  "<ListBucketResult>" <> encoding <> truncation <> count <> contents <> "</ListBucketResult>"
end

fn expect_page_error(xml :: String, reason :: String) do
  case parse_list_page(xml) do
    Ok(_) -> assert(false)
    Err(actual) -> assert_eq(actual, reason)
  end
end

test("List page preserves duplicate Contents in response order, decodes each key once and keeps truncation") do
  let contents = "<Contents><Key>z%20room%2Bnote</Key><Size>1</Size></Contents>"
    <> "<Contents><Key>a%252Fnote</Key></Contents>"
    <> "<Contents><Key>z%20room%2Bnote</Key></Contents>"
  let expected = ["z room+note", "a%2Fnote", "z room+note"]
  for flag in ["true", "false"] do
    let xml = xml_page("<EncodingType>url</EncodingType>", "<IsTruncated>" <> flag <> "</IsTruncated>",
      "<KeyCount>3</KeyCount>", contents)
    case parse_list_page("  " <> xml <> "  ") do
      Ok(page) ->
        assert_eq(page.keys, expected)
        assert_eq(page.truncated, flag == "true")
        assert(!acknowledged_key_visible(page, "z room+note"))
        assert(!terminal_page(page, "z room+note"))
      Err(_) -> assert(false)
    end
    let singleton = xml_page("<EncodingType>url</EncodingType>", "<IsTruncated>" <> flag <> "</IsTruncated>",
      "<KeyCount>1</KeyCount>", "<Contents><Key>caf%C3%A9+note</Key></Contents>")
    case parse_list_page(singleton) do
      Ok(page) ->
        assert_eq(page.keys, ["café note"])
        assert(acknowledged_key_visible(page, "café note"))
        assert_eq(terminal_page(page, "café note"), flag == "false")
      Err(_) -> assert(false)
    end
  end
end

test("List page requires the envelope, unique tags, URL encoding, Boolean truncation and exact parsed count") do
  let encoding = "<EncodingType>url</EncodingType>"
  let truncation = "<IsTruncated>false</IsTruncated>"
  let count = "<KeyCount>1</KeyCount>"
  let contents = "<Contents><Key>note</Key></Contents>"
  let invalid = "invalid ListObjectsV2 response"
  let valid = xml_page(encoding, truncation, count, contents)
  expect_page_error(String.replace(valid, "ListBucketResult", "OtherResult"), invalid)
  expect_page_error(valid <> "extra", invalid)
  for value in ["", "<EncodingType>xml</EncodingType>", encoding <> encoding] do
    expect_page_error(xml_page(value, truncation, count, contents), invalid)
  end
  for value in ["", "<IsTruncated>maybe</IsTruncated>", truncation <> truncation] do
    expect_page_error(xml_page(encoding, value, count, contents), invalid)
  end
  for value in ["", "<KeyCount>zero</KeyCount>", "<KeyCount>0</KeyCount>",
    "<KeyCount>2</KeyCount>", count <> count] do
    expect_page_error(xml_page(encoding, truncation, value, contents), invalid)
  end
  for value in ["<Contents></Contents>", "<Contents><Key>note</Key>",
    "<Contents><Key>first</Key><Key>second</Key></Contents>",
    "<Contents><Key>note</Key></Key></Contents>",
    "<Contents><Key>note</Key></Contents></Contents>"] do
    expect_page_error(xml_page(encoding, truncation, count, value), invalid)
  end
  for key in ["", "note%", "note%2", "note%Q1"] do
    let entry = "<Contents><Key>" <> key <> "</Key></Contents>"
    expect_page_error(xml_page(encoding, truncation, count, entry), "invalid URL encoding in ListObjectsV2 response")
  end
  let malformed = "<Contents><Key>note%Q1</Key></Contents><Contents></Contents>"
  expect_page_error(xml_page(encoding, truncation, "<KeyCount>2</KeyCount>", malformed),
    "invalid URL encoding in ListObjectsV2 response")
  let reversed = "<Contents></Contents><Contents><Key>note%Q1</Key></Contents>"
  expect_page_error(xml_page(encoding, truncation, "<KeyCount>2</KeyCount>", reversed), invalid)
end

fn slot_headers(kind :: String, write_id :: String, digest :: String) -> Map<String, String> do
  Map.from_list([
    ("x-amz-meta-bind-slot", kind),
    ("x-amz-meta-write-id", write_id),
    ("x-amz-meta-bind-sha256", digest)
  ])
end

fn expect_slot(headers :: Map<String, String>, kind :: String, write_id :: String, digest :: String) do
  case slot_metadata(headers) do
    Ok(slot) ->
      assert_eq(slot.kind, kind)
      assert_eq(slot.write_id, write_id)
      assert_eq(slot.digest, digest)
    Err(_) -> assert(false)
  end
end

fn expect_slot_error(headers :: Map<String, String>, expected :: String) do
  case slot_metadata(headers) do
    Ok(_) -> assert(false)
    Err(reason) -> assert_eq(reason, expected)
  end
end

test("Slot signing metadata is the fixed ordered triple with values unchanged") do
  let digest = String.repeat("ab", 32)
  let headers = signed_metadata("data", "write-01", digest)
  assert_eq(List.map(headers, fn header -> header.name end),
    ["x-amz-meta-bind-slot", "x-amz-meta-write-id", "x-amz-meta-bind-sha256"])
  assert_eq(List.map(headers, fn header -> header.value end), ["data", "write-01", digest])
  assert(valid_metadata(headers, []))
end

test("Slot identity requires all three headers, a valid write ID, hexadecimal digest and known kind") do
  let digest = String.repeat("Ab", 32)
  let headers = slot_headers("data", "write-01", digest)
  expect_slot(headers, "data", "write-01", digest)
  for name in ["x-amz-meta-bind-slot", "x-amz-meta-write-id", "x-amz-meta-bind-sha256"] do
    expect_slot_error(Map.delete(headers, name), "missing slot header " <> name)
  end
  for write_id in ["", "two words", "a/b", String.repeat("a", 129)] do
    expect_slot_error(slot_headers("data", write_id, digest), "invalid slot identity")
  end
  expect_slot_error(slot_headers("data", "write-01", String.repeat("a", 63)), "invalid slot identity")
  expect_slot_error(slot_headers("data", "write-01", String.repeat("g", 64)), "invalid slot digest")
  for kind in ["", "other"] do
    expect_slot_error(slot_headers(kind, "write-01", digest), "invalid slot kind")
  end
end

test("Closed and retired markers require the exact empty digest and a present zero content length") do
  let digest = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  for kind in ["closed", "retired"] do
    let headers = slot_headers(kind, "write-01", digest)
    expect_slot_error(headers, "missing slot header content-length")
    expect_slot(Map.put(headers, "content-length", "0"), kind, "write-01", digest)
    for length in ["", "1", "00"] do
      expect_slot_error(Map.put(headers, "content-length", length), "invalid stream marker")
    end
    let wrong_digest = Map.put(headers, "x-amz-meta-bind-sha256", String.repeat("a", 64))
    expect_slot_error(Map.put(wrong_digest, "content-length", "0"), "invalid stream marker")
    let upper_digest = "E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855"
    expect_slot_error(Map.put(slot_headers(kind, "write-01", upper_digest), "content-length", "0"),
      "invalid stream marker")
  end
end
