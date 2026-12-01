from Listing import ListPage, parse_list_page, acknowledged_key_visible, terminal_page
from ObjectStore import valid_key_length, valid_list_limit
from StreamFence import slot_key, next_index, valid_slot_index, valid_stream_cursor, valid_retirement_index, valid_write_id
from SigV4 import (
  QueryParameter,
  SigningScope,
  canonical_query,
  is_unreserved,
  sign_request,
  signing_key,
  uri_encode
)

fn vector_query() -> List<QueryParameter> do
  [
    QueryParameter { name: "z", value: "a b" },
    QueryParameter { name: "a-", value: "x/y" },
    QueryParameter { name: "a", value: "a" },
    QueryParameter { name: "a", value: "+" },
    QueryParameter { name: "é", value: "" },
    QueryParameter { name: "a", value: "" }
  ]
end

test("SigV4 unreserved set includes only the ASCII characters specified by its URI encoding") do
  let alphabet = Bytes.to_list(Bytes.from_utf8("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))
  for byte in 0..256 do
    assert_eq(is_unreserved(byte), List.contains(alphabet, byte))
  end
  assert(!is_unreserved(-1))
  assert(!is_unreserved(256))
end

test("Object key length uses byte bounds and a single list page accepts one to one thousand keys") do
  let minimum = -9223372036854775807 - 1
  for count in [minimum, -1, 0, 1025, 9223372036854775807] do
    assert(!valid_key_length(count))
  end
  for count in [1, 2, 1023, 1024] do
    assert(valid_key_length(count))
  end
  for count in [minimum, -1, 0, 1001, 9223372036854775807] do
    assert(!valid_list_limit(count))
  end
  for count in [1, 2, 999, 1000] do
    assert(valid_list_limit(count))
  end
end

test("First listing is allowed to be truncated, but terminal listing must be an exact untruncated singleton") do
  let expected = "prefix/000001.slot"
  for keys in [[], ["prefix/000002.slot"], [expected, "prefix/000002.slot"], [expected, expected]] do
    for truncated in [true, false] do
      let page = ListPage { keys: keys, truncated: truncated }
      assert(!acknowledged_key_visible(page, expected))
      assert(!terminal_page(page, expected))
    end
  end
  let concurrent = ListPage { keys: [expected], truncated: true }
  let complete = ListPage { keys: [expected], truncated: false }
  assert(acknowledged_key_visible(concurrent, expected))
  assert(acknowledged_key_visible(complete, expected))
  assert(!terminal_page(concurrent, expected))
  assert(terminal_page(complete, expected))
end

test("Slot ordinal zero is an anchor, signed Int64 maximum has no successor, and retirement begins at one") do
  let minimum = -9223372036854775807 - 1
  let maximum = 9223372036854775807
  for index in [minimum, -1] do
    assert(!valid_slot_index(index))
    assert(!valid_stream_cursor(index))
    assert(!valid_retirement_index(index))
    assert_eq(next_index(index), Err("invalid stream cursor"))
  end
  assert(valid_slot_index(0))
  assert(valid_stream_cursor(0))
  assert(!valid_retirement_index(0))
  assert_eq(next_index(0), Ok(1))
  assert(valid_slot_index(maximum))
  assert(!valid_stream_cursor(maximum))
  assert(valid_retirement_index(maximum))
  assert(valid_stream_cursor(maximum - 1))
  assert_eq(next_index(maximum - 1), Ok(maximum))
  assert_eq(next_index(maximum), Err("invalid stream cursor"))
end

test("Slot keys use fixed-width consecutive ordered ordinals and reject invalid stream prefixes") do
  assert_eq(slot_key("prefix/", 0), Ok("prefix/0000000000000000000.slot"))
  assert_eq(slot_key("prefix/", 9), Ok("prefix/0000000000000000009.slot"))
  assert_eq(slot_key("prefix/", 10), Ok("prefix/0000000000000000010.slot"))
  assert_eq(slot_key("café/", 9223372036854775807), Ok("café/9223372036854775807.slot"))
  assert_eq(slot_key("prefix/", -1), Err("invalid stream slot"))
  assert_eq(slot_key("/", 1), Err("invalid stream slot"))
  assert_eq(slot_key("prefix", 1), Err("invalid stream slot"))
  assert_eq(slot_key("prefix/../", 1), Err("invalid stream prefix"))
  assert_eq(slot_key("prefix/./", 1), Err("invalid stream prefix"))
end

test("Stable write IDs use nonempty unreserved ASCII and are limited to 128 bytes") do
  let half = "0123456789012345678901234567890123456789012345678901234567890123"
  let full = half <> half
  assert_eq(String.length(full), 128)
  assert(valid_write_id("abc-09._~"))
  assert(valid_write_id(full))
  for id in ["", "a+b", "a/b", "a b", "café", full <> "0"] do
    assert(!valid_write_id(id))
  end
end

test("SigV4 preserves path slashes and encodes UTF-8 bytes, literal percent, and reserved characters") do
  assert_eq(uri_encode("/bucket/a b//café+%2F~?", true), "/bucket/a%20b//caf%C3%A9%2B%252F~%3F")
  assert_eq(uri_encode("/~ !'()*#", false), "%2F~%20%21%27%28%29%2A%23")
end

test("SigV4 orders encoded query names, then duplicate values, and preserves empty values") do
  assert_eq(canonical_query(vector_query()), "%C3%A9=&a=&a=%2B&a=a&a-=x%2Fy&z=a%20b")
end

test("SigV4 matches the fixed synthetic R2 PUT vector computed with Python hashlib and hmac") do
  let fixture = Crypto.sha256_hex(Bytes.from_utf8("bind-signature-fixture"))
  case (signing_key(fixture), Bytes.from_hex("62696e6400766563746f720a")) do
    (Ok(key), Ok(payload)) ->
      let host = "example.us.r2.cloudflarestorage.com"
      let scope = SigningScope { host: host, region: "auto", access_key: "VECTOR" }
      let timestamp = "20261126T123456Z"
      let result = sign_request(scope,
        key,
        "PUT",
        "/bucket/a b//café+%2F~?",
        vector_query(),
        payload,
        timestamp)
      Secret.destroy(key)
      case result do
        Ok(request) ->
          assert_eq(request.target,
            "/bucket/a%20b//caf%C3%A9%2B%252F~%3F?%C3%A9=&a=&a=%2B&a=a&a-=x%2Fy&z=a%20b")
          assert_eq(request.payload_hash,
            "585d79a218f3902080026d85e043056855047d617b2ec1f29483e7048b25116e")
          assert_eq(request.authorization,
            "AWS4-HMAC-SHA256 Credential=VECTOR/20261126/auto/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=9cc0cadea0a5db4510ffda4ef64521f7f0df486e3a90611df3a9d3c8156370e5")
        Err(_) -> assert(false)
      end
    _ -> assert(false)
  end
end

test("ListObjectsV2 decodes URL-encoded keys once and keeps page order and truncation") do
  let xml = "<?xml version=\"1.0\"?><ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><EncodingType>url</EncodingType><IsTruncated>true</IsTruncated><KeyCount>2</KeyCount><Contents><Key>prefix%2Fa+b%2B%26%3C</Key></Contents><Contents><Key>prefix/caf%c3%a9%252F</Key></Contents></ListBucketResult>"
  case parse_list_page(xml) do
    Ok(page) ->
      assert_eq(page.keys, ["prefix/a b+&<", "prefix/café%2F"])
      assert(page.truncated)
    Err(_) -> assert(false)
  end
end

test("ListObjectsV2 accepts an empty page and rejects malformed or incomplete results") do
  let header = "<ListBucketResult><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>"
  case parse_list_page("#{header}<KeyCount>0</KeyCount></ListBucketResult>") do
    Ok(page) ->
      assert_eq(List.length(page.keys), 0)
      assert(!page.truncated)
    Err(_) -> assert(false)
  end
  let invalid = [
    "<Error><Code>InternalError</Code></Error>",
    "#{header}<KeyCount>1</KeyCount></ListBucketResult>",
    "#{header}<KeyCount>1</KeyCount><Contents><Key>%1</Key></Contents></ListBucketResult>",
    "#{header}<KeyCount>1</KeyCount><Contents><Key>%FF</Key></Contents></ListBucketResult>"
  ]
  for xml in invalid do
    case parse_list_page(xml) do
      Ok(_) -> assert(false)
      Err(_) -> ()
    end
  end
end
