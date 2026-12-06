from Parser import (ParserInput, decode_spec, run)
from ParserRuntime.ResultJson import result_json
from ParserRuntime.Transform import default_context
from RecordJson import encode_json_value

test("time captures complete ordinary ISO, syslog and Apache calendar spellings") do
  let spec_text = """{"spec_version":1,"match":{"kind":"text","segments":[{"lit":"sample "},{"hole":"stamp","class":"time"},{"lit":" next"}]},"fields":[{"name":"value","from":{"hole":"stamp"},"type":"string"}]}"""
  let spec = case decode_spec(spec_text) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  for stamp in [
    "2026-11-26T15:00:00.123Z",
    "2026-11-26T15:00:00+01:00",
    "2026-11-26T15:00:00+0100",
    "Jan  2 03:04:05",
    "Nov 26 15:00:00",
    "[10/Oct/2000:13:55:36 -0700]",
    "10/Oct/2000:13:55:36 -0700"
  ] do
    let result = result_json(run(spec, TextInput("sample " <> stamp <> " next"), default_context()))
    let actual = case encode_json_value(result) do
      Ok(value) -> value
      Err(reason) -> panic(reason)
    end
    let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":"#{stamp}"}}}"""
    assert_eq(actual, expected)
  end
end
