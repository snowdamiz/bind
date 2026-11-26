from Redact import (
  Policy,
  ingest_policy,
  guard_policy,
  secrets_policy,
  with_vendor_prefixes,
  scan_scalar,
  scrub_scalar
)

fn expect(value :: String,
  field :: String,
  typed_number :: Bool,
  policy :: Policy,
  wanted :: String) do
  case scrub_scalar(value, field, typed_number, policy) do
    Ok(clean) -> assert(clean == wanted)
    Err(_) -> assert(false)
  end
end

fn masked(value :: String, wanted :: String) do
  expect(value, "", false, guard_policy(), wanted)
end

test("PEM and JWT conformance") do
  let begin = "-----BEGIN "
  masked("key #{begin}PRIVATE KEY-----\nfixture-only\n-----END PRIVATE KEY----- ok",
    "key <secret:private_key> ok")
  masked("#{begin}OPENSSH PRIVATE KEY-----\r\nfixture-only\r\n-----END OPENSSH PRIVATE KEY-----",
    "<secret:private_key>")
  masked("#{begin}ENCRYPTED PRIVATE KEY-----\nfixture without terminator", "<secret:private_key>")
  masked("jwt=e30.e30.c3ludGhldGlj.", "jwt=<secret:jwt>.")
  masked("eyJhbGciOiJub25lIn0.e30.c3ludGhldGlj", "<secret:jwt>")
  masked("bm90anNvbg.e30.c3ludGhldGlj W10.e30.c3ludGhldGlj e30..e30",
    "bm90anNvbg.e30.c3ludGhldGlj W10.e30.c3ludGhldGlj e30..e30")
  masked("-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----",
    "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----")
end

test("auth headers, key values and URL userinfo conformance") do
  masked("AUTHORIZATION: Bearer fixture only\nCookie: a=fixture; b=fixture\nSet-Cookie: id=fixture; Secure\nnext",
    "AUTHORIZATION: <secret:auth_header>\nCookie: <secret:auth_header>\nSet-Cookie: <secret:auth_header>\nnext")
  masked("password=fixture passwd:'fixture with spaces' secret: fixture",
    "password=<secret:kv_secret> passwd:'<secret:kv_secret>' secret: <secret:kv_secret>")
  masked("api_key=\"fixture with \\\"quoted\\\" text\" token=fixture",
    "api_key=\"<secret:kv_secret>\" token=<secret:kv_secret>")
  masked("{\"\\u0074oken\": \"synthetic\", \"password\":42,\"secret\":{\"nested\":[\"fixture\",{}]},\"ok\":9}",
    "{\"\\u0074oken\": \"<secret:kv_secret>\", \"password\":\"<secret:kv_secret>\",\"secret\":\"<secret:kv_secret>\",\"ok\":9}")
  masked("{\"body\":\"Authorization: Bearer fixture\",\"authorization\":\"synthetic\",\"ok\":9}",
    "{\"body\":\"Authorization: <secret:auth_header>\",\"authorization\":\"<secret:auth_header>\",\"ok\":9}")
  masked("db https://fixture:p%40ss@example.test/a?ok=yes",
    "db https://<secret:url_credentials>@example.test/a?ok=yes")
  masked("db ssh://fixture@example.test/path",
    "db ssh://<secret:url_credentials>@example.test/path")
  masked("db https://fixture:an@at@example.test/x",
    "db https://<secret:url_credentials>@example.test/x")
  masked("retry_password=ready CookieJar=enabled https://example.test/a",
    "retry_password=ready CookieJar=enabled https://example.test/a")
end

test("all ten vendor token prefixes and word boundaries") do
  for prefix in [
    "ghp_",
    "github_pat_",
    "gho_",
    "ghu_",
    "ghs_",
    "ghr_",
    "bpk_",
    "bsk_",
    "bpat_",
    "bprj_"
  ] do
    expect("token path #{prefix}SYNTHETIC_ONLY.",
      "",
      false,
      secrets_policy(),
      "token path <secret:vendor_token>.")
    expect("x#{prefix}fixture #{prefix}",
      "",
      false,
      secrets_policy(),
      "x#{prefix}fixture #{prefix}")
  end
end

test("vendor prefixes extend the built-in table through rule data") do
  case with_vendor_prefixes(secrets_policy(), ["fixture-provider-"]) do
    Ok(policy) ->
      expect("fixture-provider-synthetic ghp_SYNTHETIC",
        "",
        false,
        policy,
        "<secret:vendor_token> <secret:vendor_token>")
    Err(_) -> assert(false)
  end
  case with_vendor_prefixes(secrets_policy(), ["bad prefix"]) do
    Ok(_) -> assert(false)
    Err(_) -> assert(true)
  end
end

test("PII detector positives and boundaries") do
  masked("pay 4111111111111111 or 4111-1111-1111-1111 or 4111 1111 1111 1111",
    "pay <card> or <card> or <card>")
  masked("boundaries 0000000000067 and 0000000000000000067", "boundaries <card> and <card>")
  expect("counter=4111111111111112 size=123456789012345678901",
    "",
    false,
    ingest_policy(),
    "counter=4111111111111112 size=123456789012345678901")
  masked("id=900-12-0000 or 900 12 0000", "id=<us_ssn> or <us_ssn>")
  expect("id=900-123-0000 or 900-12-000",
    "",
    false,
    ingest_policy(),
    "id=900-123-0000 or 900-12-000")
  masked("send to (fixture+dev@example.test), or fixture.o'neil@sub.example.test.",
    "send to (<email>), or <email>.")
  masked("bad a@b foo..bar@example.test @example.test",
    "bad a@b foo..bar@example.test @example.test")
  masked("url=https://example.test/fixture@example.test note={fixture@example.test}🙂",
    "url=https://example.test/<email> note={<email>}🙂")
  masked("call +442079460958, (202) 555-0100, +1 202.555.0101 or 2025550102",
    "call <phone>, <phone>, <phone> or <phone>")
  masked("src=192.0.2.1:443 to [2001:db8::1]:443 via ::ffff:192.0.2.2 or 2001:db8:0:1:2:3:4:5",
    "src=<ip>:443 to [<ip>]:443 via <ip> or <ip>")
  masked("src=192.0.2.1. to :: and fe80::1%fixture0", "src=<ip>. to <ip> and <ip>%fixture0")
  masked("bad 300.0.2.1 2001::db8::1 2001:db8:0:1:2:3:4 1:2:3:4:5:6:7:8:9",
    "bad 300.0.2.1 2001::db8::1 2001:db8:0:1:2:3:4 1:2:3:4:5:6:7:8:9")
end

test("guard-only thresholds and stage defaults") do
  let trace = "0123456789abcdef0123456789abcdef"
  let opaque = "ABCDEFGHIJKLMNOPQRSTUVWXYZ012345"
  let minimum = "ABCDEFGHIJKLMNOPQRSTUVWX"
  masked(trace, "<secret:high_entropy>")
  masked(opaque, "<secret:high_entropy>")
  masked(minimum, "<secret:high_entropy>")
  masked("ABCDEFGHIJKLMNOPQRSTUVW", "ABCDEFGHIJKLMNOPQRSTUVW")
  masked("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
  masked("abcdefghiijjkkllabcdefghiijjkkll", "abcdefghiijjkkllabcdefghiijjkkll")
  masked("count=123456789 value=12345678", "count=<long_digits> value=12345678")
  expect("123456789", "count", true, guard_policy(), "123456789")
  expect("123456789", "count", false, guard_policy(), "<long_digits>")
  let clean_ingest = "trace=#{trace} count=123456789 addr=192.0.2.1 phone=+442079460958"
  expect(clean_ingest, "", false, ingest_policy(), clean_ingest)
  expect("mail=fixture@example.test id=900-12-0000",
    "",
    false,
    secrets_policy(),
    "mail=fixture@example.test id=900-12-0000")
end

test("guard heuristics preserve coverage of an overlapping header") do
  masked("ABCDEFGHIJKLMNOPQRSTUVWXYZ/Authorization: Bearer fixture",
    "<secret:high_entropy>: <secret:auth_header>")
end

test("scalar field names protect structured record values") do
  let p = ingest_policy()
  expect("short synthetic value", "AuThOrIzAtIoN", false, p, "<secret:auth_header>")
  expect("short synthetic value", "token", false, p, "<secret:kv_secret>")
  expect("1234", "api_key", true, p, "<secret:kv_secret>")
  expect("fixture@example.test", "contact", false, p, "<email>")
  expect("short synthetic value", "token_count", false, p, "short synthetic value")
  expect("", "secret", false, p, "")
end

fn structured_values() -> List<String>!String do
  let record = Json.parse("{\"body\":{\"msg\":\"fixture@example.test\"},\"tpl\":{\"args\":[\"fixture@example.test\"]},\"attrs\":{\"Authorization\":\"synthetic only\"},\"edge\":{\"fields\":{\"password\":\"synthetic only\"}}}")?
  let body = Json.object_get(record, "body")?
  let message = Json.as_string(Json.object_get(body, "msg")?)?
  let tpl = Json.object_get(record, "tpl")?
  let args = Json.object_get(tpl, "args")?
  let arg = Json.as_string(Json.array_get(args, 0)?)?
  let attrs = Json.object_get(record, "attrs")?
  let auth = Json.as_string(Json.object_get(attrs, "Authorization")?)?
  let edge = Json.object_get(record, "edge")?
  let fields = Json.object_get(edge, "fields")?
  let secret = Json.as_string(Json.object_get(fields, "password")?)?
  let p = ingest_policy()
  Ok([
    scrub_scalar(message, "msg", false, p)?,
    scrub_scalar(arg, "", false, p)?,
    scrub_scalar(auth, "Authorization", false, p)?,
    scrub_scalar(secret, "password", false, p)?
  ])
end

test("one scalar API handles all four decoded record locations") do
  case structured_values() do
    Ok(values) -> assert_eq(values,
      ["<email>", "<email>", "<secret:auth_header>", "<secret:kv_secret>"])
    Err(_) -> assert(false)
  end
end

test("UTF-8 span offsets and canonical tokens") do
  let input = "水 mail fixture@example.test 🙂"
  let hits = scan_scalar(input, "", false, ingest_policy())
  assert_eq(List.length(hits), 1)
  let hit = List.get(hits, 0)
  assert_eq(hit.start, 9)
  assert_eq(hit.stop, 29)
  assert_eq(hit.detector, "email")
  assert_eq(hit.replacement, "<email>")
  masked(input, "水 mail <email> 🙂")
  let tag = "<email:0123456789012345>"
  let inner = "<email:~" <> String.repeat("0123456789abcdef", 4) <> ">"
  let already = "password=<secret:kv_secret> " <> tag <> " " <> inner
  masked(already, already)
  masked("Authorization: <secret:auth_header>", "Authorization: <secret:auth_header>")
  masked("<email:fixture@example.test>", "<email:<email>>")
  masked("{\"password\":\"<secret:kv_secret>\"}", "{\"password\":\"<secret:kv_secret>\"}")
end

fn fixture(index :: Int) -> (String, String) do
  case index % 12 do
    0 -> ("-----BEGIN PRIVATE KEY-----\nfixture#{index}\n-----END PRIVATE KEY-----",
      "<secret:private_key>")
    1 -> ("e30.e30.c3ludGhldGlj#{index}", "<secret:jwt>")
    2 -> ("Authorization: Bearer synthetic-#{index}", "Authorization: <secret:auth_header>")
    3 -> ("bsk_FIXTURE_#{index}", "<secret:vendor_token>")
    4 -> ("password='synthetic value #{index}'", "password='<secret:kv_secret>'")
    5 -> ("https://fake:synthetic#{index}@example.test/",
      "https://<secret:url_credentials>@example.test/")
    6 -> ("4111111111111111 (fixture #{index})", "<card> (fixture #{index})")
    7 -> ("900-12-0000 (fixture #{index})", "<us_ssn> (fixture #{index})")
    8 -> ("fixture#{index}@example.test", "<email>")
    9 -> ("+12025550100 (fixture #{index})", "<phone> (fixture #{index})")
    10 -> ("192.0.2.#{index}", "<ip>")
    _ -> ("0123456789abcdefABCDEFGHIJ#{index} run=123456789#{index}",
      "<secret:high_entropy> run=<long_digits>")
  end
end

test("200 generated synthetic secrets and PII strings are masked") do
  for index in 0..200 do
    let (raw, wanted) = fixture(index)
    masked(raw, wanted)
  end
end

test("200 clean controls remain unchanged") do
  for index in 0..200 do
    let clean = "worker=#{index} level=info status=200 elapsed=3.5ms note=réussi"
    masked(clean, clean)
  end
end

test("long clean input and distant match preserve surrounding bytes") do
  let text = String.repeat("α health ok ", 5000)
  expect(text, "", false, ingest_policy(), text)
  expect(text <> "fixture@example.test " <> text,
    "",
    false,
    ingest_policy(),
    text <> "<email> " <> text)
end
