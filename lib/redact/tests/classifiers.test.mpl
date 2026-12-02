from Redact import guard_policy, secrets_policy, with_vendor_prefixes, scan_scalar, scrub_scalar
from Redact.Lexer import Input, input, byte, digit, alpha, alnum, hex, word, space, horizontal
from Redact.Context import ContextMatch, key_detector, assignment, url_credentials
from Redact.Personal import email, phone, ip
from Redact.Secrets import jwt
from Redact.Heuristics import high_entropy, long_digits

fn check_byte_classes(c :: Int) do
  # Expected membership comes from literal ASCII sets, independent of the
  # numeric range implementation and result laws.
  let digits = Bytes.to_list(Bytes.from_utf8("0123456789"))
  let letters = Bytes.to_list(Bytes.from_utf8("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"))
  let hex_digits = Bytes.to_list(Bytes.from_utf8("0123456789ABCDEFabcdef"))
  let words = Bytes.to_list(Bytes.from_utf8("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_"))
  assert_eq(digit(c), List.contains(digits, c))
  assert_eq(alpha(c), List.contains(letters, c))
  assert_eq(alnum(c), List.contains(digits, c) || List.contains(letters, c))
  assert_eq(hex(c), List.contains(hex_digits, c))
  assert_eq(word(c), List.contains(words, c))
  assert_eq(space(c), List.contains([9, 10, 13, 32], c))
  assert_eq(horizontal(c), List.contains([9, 32], c))
end

test("lexer character classes cover every byte and signed Int sentinels") do
  for c in 0..256 do
    check_byte_classes(c)
  end
  let minimum = -9223372036854775807 - 1
  for c in [minimum, -2, -1, 256, 9223372036854775807] do
    check_byte_classes(c)
  end
end

# The classifiers in the other modules are private. Exercise their compiled
# decisions through their real callers instead of exporting test-only APIs.
fn check_context(hit :: Option<ContextMatch>,
  start :: Int,
  stop :: Int,
  resume :: Int,
  detector :: String) do
  case hit do
    Some(value) ->
      assert_eq(value.start, start)
      assert_eq(value.stop, stop)
      assert_eq(value.resume, resume)
      assert_eq(value.detector, detector)
      assert_eq(value.quote, false)
    None -> assert(false)
  end
end

test("context classifiers locate synthetic named values and keep boundaries") do
  for (key, detector) in [
    ("Authorization", "auth_header"),
    ("Cookie", "auth_header"),
    ("Set-Cookie", "auth_header"),
    ("Password", "kv_secret"),
    ("Passwd", "kv_secret"),
    ("Secret", "kv_secret"),
    ("Token", "kv_secret"),
    ("Api_Key", "kv_secret")
  ] do
    for name in [key, String.to_lower(key)] do
      assert_eq(key_detector(name), detector)
      let prefix = name <> ":\t"
      let start = String.length(prefix)
      let stop = start + String.length("fixture")
      check_context(assignment(input(prefix <> "fixture\nnext"), 0, 0), start, stop, stop, detector)
    end
  end
  assert_eq(key_detector("elapsed"), "")
  check_context(assignment(input("password=fixture;"), 0, 0), 9, 16, 16, "kv_secret")
  let fixture = "fixture:synthetic"
  for scheme in ["https://", "fixture+v1.test-scheme://"] do
    let start = String.length(scheme)
    let stop = start + String.length(fixture)
    check_context(url_credentials(input(scheme <> fixture <> "@example.test/"), 0),
      start,
      stop,
      stop + 1,
      "url_credentials")
  end
end

test("personal classifiers use synthetic mail, reserved phone and documentation IP fixtures") do
  let address = "fixture+lab@sub-domain.example.test"
  assert_eq(email(input(address), 0), String.length(address))
  for number in ["202 555 0100", "202-555-0100", "202.555.0100"] do
    assert_eq(phone(input(number), 0), String.length(number))
  end
  for address in ["2001:db8:0:1:2:3:4:5", "2001:db8:0:1:2:3:4::", "2001:db8::1", "::"] do
    assert_eq(ip(input(address), 0), String.length(address))
  end
  # Seven explicit groups require compression; this is an address grammar
  # regression, not a secret fixture.
  assert_eq(ip(input("2001:db8:0:1:2:3:4"), 0), 0)
end

test("secret and heuristic callers preserve synthetic detector thresholds") do
  for fixture in ["e30.e30.c3ludGhldGlj", "e30.fixture-only.synthetic_fixture"] do
    assert_eq(jwt(input(fixture), 0), String.length(fixture))
  end
  assert_eq(high_entropy(input("ABCDEFGHIJKLMNOPQRSTUVWX"), 0), 24)
  assert_eq(high_entropy(input("ABCDEFGHIJKLMNOPQRST+/-_"), 0), 24)
  assert_eq(high_entropy(input("ABCDEFGHIJKLMNOPQRSTUVW"), 0), 0)
  assert_eq(long_digits(input("123456789"), 0), 9)
  assert_eq(long_digits(input("12345678"), 0), 0)
end

test("long digits respects every bounded view of a synthetic digit run") do
  for prefix in ["", "x", "é"] do
    let start = Bytes.length(Bytes.from_utf8(prefix))
    for length in 0..13 do
      let fixture = prefix <> String.repeat("7", length) <> "z"
      let fixture_bytes = Bytes.to_list(Bytes.from_utf8(fixture))
      let source = input(fixture)
      assert_eq(source.size, List.length(fixture_bytes))
      let sizes = source.size + 1
      for size in 0..sizes do
        let view = Input { raw: source.raw, bytes: source.bytes, size: size }
        let run_end = start + length
        let stop = if size < run_end do
          size
        else
          run_end
        end
        assert_eq(byte(view, -1), -1)
        let offsets = size + 1
        for at in 0..offsets do
          let expected_byte = if at == size do
            -1
          else
            List.get(fixture_bytes, at)
          end
          assert_eq(byte(view, at), expected_byte)
          let expected_end = if at == start && stop - start >= 9 do
            stop
          else
            at
          end
          assert_eq(long_digits(view, at), expected_end)
        end
      end
    end
  end
end

test("redact configuration and existing canonical tokens retain their contracts") do
  let prefixes = ["fixture-provider-", "fixture_X"]
  case with_vendor_prefixes(secrets_policy(), prefixes) do
    Ok(policy) -> assert_eq(policy.extra_vendor_prefixes, prefixes)
    Err(_) -> assert(false)
  end
  for prefixes in [[""], ["bad prefix"]] do
    case with_vendor_prefixes(secrets_policy(), prefixes) do
      Ok(_) -> assert(false)
      Err(reason) -> assert_eq(reason, "invalid vendor token prefix")
    end
  end
  let guard = guard_policy()
  for value in [
    "<email:0123456789abcdef>",
    "<phone:0123456789abcdef>",
    "<email:~" <> String.repeat("0123456789abcdef", 4) <> ">"
  ] do
    assert_eq(List.length(scan_scalar(value, "", false, guard)), 0)
    case scrub_scalar(value, "", false, guard) do
      Ok(clean) -> assert_eq(clean, value)
      Err(_) -> assert(false)
    end
  end
end
