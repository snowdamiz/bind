from Parser import (
  decode_spec,
  run_record
)
from ParserRuntime.ResultJson import result_json
from ParserRuntime.Transform import default_context
from Record import decode_segment_record
from RecordJson import (
  JsonValue,
  encode_json_value
)

fn smoke() -> String!String do
  let spec = decode_spec("""
    {"spec_version":1,"match":{"kind":"text","segments":[{"lit":"event "},{"hole":"data","class":"json"}]},
    "fields":[{"name":"data","type":"json","from":{"hole":"data"}}]}
    """)?
  let body = Json.encode_string("""event {"id":9007199254740993}""")
  let wire = """
    {"project_id":42,"env":"prod","service":"checkout","release":"r1","ts":100,"observed_ts":123,
    "severity":9,"attrs":{},"body":
    """
    <> body
    <> "}"
  let record = decode_segment_record(wire)?
  let result = run_record(spec, record, default_context())
  encode_json_value(result_json(result))
end

fn main() do
  let expected = """{"matched":true,"fields":{"data":{"status":"ok","type":"json","value":{"id":9007199254740993}}}}"""
  case smoke() do
    Ok(actual) ->
      if actual == expected do
        println("parser dependency matched")
      else
        println(actual)
        Process.exit(1)
      end
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
