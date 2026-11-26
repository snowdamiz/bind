from Listing import ListPage, parse_list_page
from SigV4 import (
  QueryParameter,
  SigningScope,
  canonical_query,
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
