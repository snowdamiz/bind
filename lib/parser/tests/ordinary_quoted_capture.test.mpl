from Parser import (ParserInput, decode_spec, run)
from ParserRuntime.ResultJson import result_json
from ParserRuntime.Transform import default_context
from RecordJson import encode_json_value

test("quoted hole consumes its delimiters and returns decoded string") do
  let spec_text = """{"spec_version":1,"match":{"kind":"text","segments":[{"lit":"label "},{"hole":"value","class":"quoted"},{"lit":" next"}]},"fields":[{"name":"value","from":{"hole":"value"},"type":"string"}]}"""
  let spec = case decode_spec(spec_text) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  for (spelling, decoded) in [
    ("'hello world'", "hello world"),
    ("'today\\'s lunch'", "today's lunch"),
    (Json.encode_string("café"), "café"),
    (Json.encode_string("say \"hello\""), "say \"hello\""),
    (Json.encode_string("line one\nline two"), "line one\nline two"),
    (Json.encode_string("folder\\name"), "folder\\name")
  ] do
    let result = result_json(run(spec, TextInput("label " <> spelling <> " next"), default_context()))
    let actual = case encode_json_value(result) do
      Ok(value) -> value
      Err(reason) -> panic(reason)
    end
    let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":"""
      <> Json.encode_string(decoded)
      <> "}}}"
    assert_eq(actual, expected)
  end
end
