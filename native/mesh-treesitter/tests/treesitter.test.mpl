from Bindings.Treesitter import scan_file

fn require_error(result :: Bytes!String) -> String do
  case result do
    Ok(_) -> panic("expected a scan error")
    Err(message) -> message
  end
end

test("ABI returns bounded source and language errors") do
  let oversized = case Bytes.repeat(0, 524289) do
    Ok(bytes) -> bytes
    Err(_) -> panic("could not allocate fixture")
  end
  let malformed = case Bytes.from_hex("ff") do
    Ok(bytes) -> bytes
    Err(_) -> panic("bad hex fixture")
  end
  let long_line = case Bytes.repeat(97, 2001) do
    Ok(bytes) -> bytes
    Err(_) -> panic("could not allocate fixture")
  end
  assert_eq(require_error(scan_file("swift", oversized)), "SOURCE_TOO_LARGE")
  assert_eq(require_error(scan_file("js", malformed)), "INVALID_UTF8")
  assert_eq(require_error(scan_file("ts", long_line)), "LINE_TOO_LONG")
  assert_eq(require_error(scan_file("python", Bytes.empty())), "UNSUPPORTED_LANGUAGE")
  assert_eq(require_error(scan_file("go", Bytes.empty())), "UNSUPPORTED_LANGUAGE")
end

test("ABI returns UTF-8 facts after a failed scan") do
  assert_eq(require_error(scan_file("go", Bytes.empty())), "UNSUPPORTED_LANGUAGE")
  let facts = case scan_file("js", Bytes.empty()) do
    Ok(output) -> output
    Err(message) -> panic(message)
  end
  let text = case Bytes.to_utf8(facts) do
    Ok(value) -> value
    Err(message) -> panic(message)
  end
  assert_eq(text,
    """{"extractor_version":1,"language":"js","has_syntax_errors":false,"declarations":[],"imports":[],"exports":[],"string_constants":[],"calls":[]}""")
end
