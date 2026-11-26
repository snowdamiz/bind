from Record import (
  RawRecord,
  TemplateCapture,
  CallSite
)
from RecordJson import JsonValue
from Redact import (
  Policy,
  scrub_scalar
)
from Redact.Context import key_detector
from Redact.Lexer import (
  fixed,
  hex,
  input
)

fn scrub_text(text :: String, field :: String, policy :: Policy) -> String!String do
  if String.contains(text, "<email:~") || String.contains(text, "<phone:~") do
    return Err("edge pseudonym requires registry validation")
  end
  scrub_scalar(text, field, false, policy)
end

pub fn scope_matches(restriction :: Option<String>, value :: String) -> Bool do
  case restriction do
    None -> true
    Some(allowed) -> allowed == value
  end
end

pub fn checked_identity(value :: String, policy :: Policy) -> Unit!String do
  let scrubbed = scrub_text(value, "", policy)?
  if scrubbed == value do
    Ok(())
  else
    Err("identity contains a sensitive value")
  end
end

fn scrub_json(value :: JsonValue, field :: String, policy :: Policy) -> JsonValue!String do
  let detector = key_detector(field)
  if detector != "" do
    return Ok(JsonString("<secret:" <> detector <> ">"))
  end
  case value do
    JsonString(text) ->
      let scrubbed = scrub_text(text, field, policy)?
      Ok(JsonString(scrubbed))
    JsonNumber(token) ->
      let scrubbed = scrub_scalar(token, field, true, policy)?
      if scrubbed == token do
        Ok(value)
      else
        Ok(JsonString(scrubbed))
      end
    JsonArray(values) ->
      let scrubbed = for item in values do
        scrub_json(item, "", policy)?
      end
      Ok(JsonArray(scrubbed))
    JsonObject(values) ->
      let scrubbed = for pair in values do
        let (key, item) = pair
        let safe_key = scrub_text(key, "", policy)?
        let safe_item = scrub_json(item, key, policy)?
        (safe_key, safe_item)
      end
      Ok(JsonObject(scrubbed))
    _ -> Ok(value)
  end
end

fn scrub_attrs(attrs :: Map<String, String>, policy :: Policy) -> Map<String, String>!String do
  let entries = for pair in Map.to_list(attrs) do
    let (key, value) = pair
    let safe_key = scrub_text(key, "", policy)?
    let safe_value = scrub_text(value, key, policy)?
    (safe_key, safe_value)
  end
  let scrubbed = Map.from_list(entries)
  if Map.size(scrubbed) == Map.size(attrs) do
    Ok(scrubbed)
  else
    Err("attribute keys collide after redaction")
  end
end

fn scrub_optional<T, U>(value :: Option<T>, scrub :: Fun(T) -> U!String) -> Option<U>!String do
  case value do
    None -> Ok(None)
    Some(item) ->
      let safe = scrub(item)?
      Ok(Some(safe))
  end
end

fn scrub_template(tpl :: TemplateCapture, policy :: Policy) -> TemplateCapture!String do
  let strings = for string in tpl.strings do
    scrub_text(string, "", policy)?
  end
  let args = for arg in tpl.args do
    scrub_json(arg, "", policy)?
  end
  Ok(TemplateCapture { strings: strings, args: args })
end

fn scrub_callsite(site :: CallSite, policy :: Policy) -> CallSite!String do
  let file = scrub_text(site.file, "", policy)?
  let function = scrub_optional(site.function, fn text -> scrub_text(text, "", policy) end)?
  Ok(%{site | file: file, function: function})
end

fn scrub_correlation(value :: String, hex_width :: Int, policy :: Policy) -> String!String do
  let source = input(value)
  if source.size == hex_width && fixed(source, 0, hex_width, hex) do
    Ok(value)
  else
    scrub_text(value, "", policy)
  end
end

pub fn scrub_record(record :: RawRecord, policy :: Policy) -> RawRecord!String do
  let body = scrub_optional(record.body, fn value -> scrub_json(value, "", policy) end)?
  let tpl = scrub_optional(record.tpl, fn value -> scrub_template(value, policy) end)?
  let callsite = scrub_optional(record.callsite, fn value -> scrub_callsite(value, policy) end)?
  let attrs = scrub_attrs(record.attrs, policy)?
  let trace_id = scrub_optional(record.trace_id,
    fn value -> scrub_correlation(value, 32, policy) end)?
  let span_id = scrub_optional(record.span_id,
    fn value -> scrub_correlation(value, 16, policy) end)?
  Ok(%{record |
    body: body,
    tpl: tpl,
    callsite: callsite,
    attrs: attrs,
    trace_id: trace_id,
    span_id: span_id
  })
end
