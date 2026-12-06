from Parser import (ParserInput, decode_spec, run)
from ParserRuntime.ResultJson import result_json
from ParserRuntime.Transform import default_context
from RecordJson import encode_json_value

test("JSON hole consumes a complete object or array and returns typed JSON") do
  let spec_text = """{"spec_version":1,"match":{"kind":"text","segments":[{"lit":"item "},{"hole":"value","class":"json"},{"lit":" next"}]},"fields":[{"name":"value","from":{"hole":"value"},"type":"json"}]}"""
  let spec = case decode_spec(spec_text) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  for (spelling, expected_value) in [
    ("""{}""", """{}"""),
    ("""[]""", """[]"""),
    ("""{"name": "plum", "count": 3}""", """{"name":"plum","count":3}"""),
    ("""[true, null, {"tags":["blue","green"]}]""", """[true,null,{"tags":["blue","green"]}]"""),
    ("""{"note":"color [blue]","label":"say \\"hello\\""}""",
      """{"note":"color [blue]","label":"say \\"hello\\""}""")
  ] do
    let result = result_json(run(spec, TextInput("item " <> spelling <> " next"), default_context()))
    let actual = case encode_json_value(result) do
      Ok(value) -> value
      Err(reason) -> panic(reason)
    end
    let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"json","value":"""
      <> expected_value
      <> "}}}"
    assert_eq(actual, expected)
  end
end
