from Parser import (
  ParserInput,
  decode_spec,
  run
)
from ParserRuntime.ResultJson import result_json
from ParserRuntime.Transform import default_context
from RecordJson import encode_json_value

test("IP captures an ordinary IPv4 address before following text") do
  let spec_text = """{"spec_version":1,"match":{"kind":"text","segments":[{"lit":"sample "},{"hole":"v","class":"ip"},{"lit":" next"}]},"fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}"""
  let spec = case decode_spec(spec_text) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  let result = result_json(run(spec, TextInput("sample 192.0.2.10 next"), default_context()))
  let actual = case encode_json_value(result) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":"192.0.2.10"}}}"""
  assert_eq(actual, expected)
end
