from Parser import (
  ParserInput,
  decode_spec,
  run
)
from ParserRuntime.ResultJson import result_json
from ParserRuntime.Transform import default_context
from RecordJson import encode_json_value

fn expect_hole(class :: String, following :: String, input :: String, value :: String) -> Unit!String do
  let spec_text = """{"spec_version":1,"match":{"kind":"text","segments":[{"lit":"sample "},{"hole":"v","class":"""
    <> Json.encode_string(class)
    <> """},{"lit":"""
    <> Json.encode_string(following)
    <> """}]},"fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}"""
  let spec = decode_spec(spec_text)?
  let result = result_json(run(spec, TextInput(input), default_context()))
  let actual = encode_json_value(result)?
  let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":"""
    <> Json.encode_string(value)
    <> "}}}"
  assert_eq(actual, expected)
  Ok(())
end

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

test("UUID consumes the five hexadecimal groups and preserves case") do
  let value = "01234567-89ab-CDef-0123-456789abcdef"
  verify(expect_hole("uuid", " next", "sample " <> value <> " next", value))
end

test("hex captures prefixed and unprefixed digit runs unchanged") do
  for value in ["0xAB12", "0Xbc34", "a19F"] do
    verify(expect_hole("hex", " next", "sample " <> value <> " next", value))
  end
end
