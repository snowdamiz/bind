from LoadPlan import Projection
from Record import RawRecord, TemplateCapture
from RecordJson import JsonValue, encode_json_value

fn raw_body_value(value :: JsonValue) -> String!String do
  case value do
    JsonString(text) -> Ok(text)
    _ -> encode_json_value(value)
  end
end

fn rendered_template(tpl :: TemplateCapture) -> String!String do
  if List.length(tpl.strings) != List.length(tpl.args) + 1 do
    return encode_json_value(JsonObject([
      ("strings", JsonArray(List.map(tpl.strings, fn text -> JsonString(text) end))),
      ("args", JsonArray(tpl.args))
    ]))
  end
  let values = for arg in tpl.args do
    raw_body_value(arg)?
  end
  let leading = for (literal, value) in List.zip(tpl.strings, values) do
    literal <> value
  end
  Ok(String.join(leading, "") <> List.last(tpl.strings))
end

fn raw_log_body(record :: RawRecord) -> String!String do
  case record.body do
    Some(body) -> raw_body_value(body)
    None ->
      case record.tpl do
        Some(tpl) -> rendered_template(tpl)
        None -> Ok("")
      end
  end
end

fn raw_log_ingest_time(ns :: Int) -> String!String do
  let date = DateTime.from_unix_secs(ns / 1000000000)?
  let fraction = "000#{ns / 1000000 % 1000}"
  let length = String.length(fraction)
  let seconds = String.replace(String.slice(DateTime.to_iso8601(date), 0, 19), "T", " ")
  Ok(seconds <> "." <> String.slice(fraction, length - 3, length))
end

pub fn log_dimensions(record :: RawRecord) -> List<(String, JsonValue)>!String do
  Ok([
    ("env", JsonString(record.env)),
    ("service", JsonString(record.service_name)),
    ("release", JsonString(record.release)),
    ("ingest_ts", JsonString(raw_log_ingest_time(record.observed_ts)?)),
    ("severity", JsonNumber(String.from(record.severity)))
  ])
end

pub fn raw_log_content(record :: RawRecord) -> List<(String, JsonValue)>!String do
  if Option.is_some(record.edge) do
    return Err("edge record requires its published parser")
  end
  let (source, args) = case record.tpl do
    Some(tpl) -> (1, encode_json_value(JsonArray(tpl.args))?)
    None -> (0, "")
  end
  let attrs = for (key, value) in Map.to_list(record.attrs) do
    (key, JsonString(value))
  end
  Ok([
    ("body", JsonString(raw_log_body(record)?)),
    ("args", JsonString(args)),
    ("src", JsonNumber(String.from(source))),
    ("attrs", JsonObject(attrs)),
    ("trace_id", JsonString(Option.unwrap_or(record.trace_id, ""))),
    ("span_id", JsonString(Option.unwrap_or(record.span_id, "")))
  ])
end

pub fn project_raw_log(record :: RawRecord) -> Projection!String do
  let dimensions = log_dimensions(record)?
  let content = raw_log_content(record)?
  let payload = encode_json_value(JsonObject(dimensions ++ content))?
  Ok(Projected(payload, None))
end
