pub struct SourceSpan do
  file :: String
  start_byte :: Int
  end_byte :: Int
  line :: Int
  column :: Int
  end_line :: Int
  end_column :: Int
end deriving(Eq, Debug)

pub struct SwiftSyntax do
  kind :: String
  text :: String
  span :: SourceSpan
  swift :: Option<Json>
end

pub struct SwiftArgument do
  label :: String
  value :: SwiftSyntax
end

pub struct SwiftCall do
  callee :: SwiftSyntax
  span :: SourceSpan
  arguments :: List<SwiftArgument>
end

pub struct SwiftFileFacts do
  file :: String
  has_errors :: Bool
  calls :: List<SwiftCall>
  calls_by_span :: Map<Int, SwiftCall>
  constants :: Json
  shadows_string :: Bool
  shadows_swift :: Bool
end

fn text_field(value :: Json, field :: String) -> String!String do
  Json.as_string(Json.object_get(value, field)?)
end

fn int_field(value :: Json, field :: String) -> Int!String do
  Json.as_int(Json.object_get(value, field)?)
end

pub fn decode_span(file :: String, value :: Json) -> SourceSpan!String do
  let start = int_field(value, "start_byte")?
  let stop = int_field(value, "end_byte")?
  if start < 0 || start > stop || stop > 524288 do
    return Err("invalid FileFacts byte span")
  end
  Ok(SourceSpan {
    file: file,
    start_byte: start,
    end_byte: stop,
    line: int_field(value, "line")?,
    column: int_field(value, "column")?,
    end_line: int_field(value, "end_line")?,
    end_column: int_field(value, "end_column")?
  })
end

pub fn decode_syntax(file :: String, value :: Json) -> SwiftSyntax!String do
  let span = decode_span(file, Json.object_get(value, "span")?)?
  let text = text_field(value, "text")?
  if Bytes.length(Bytes.from_utf8(text)) != span.end_byte - span.start_byte do
    return Err("invalid FileFacts syntax length")
  end
  let shape = case Json.object_get(value, "swift") do
    Ok(shape) -> Some(shape)
    Err(_) -> None
  end
  Ok(SwiftSyntax { kind: text_field(value, "kind")?, text: text, span: span, swift: shape })
end

pub fn json_items(array :: Json) -> List<Json>!String do
  let count = Json.array_length(array)?
  let items = for index in 0..count do
    Json.array_get(array, index)?
  end
  Ok(items)
end

pub fn decode_arguments(file :: String, value :: Json) -> List<SwiftArgument>!String do
  let args = for entry in json_items(value)? do
    let label = Json.object_get(entry, "label")?
    let name = if Json.is_null(label) do
      ""
    else
      text_field(label, "text")?
    end
    let value = decode_syntax(file, Json.object_get(entry, "value")?)?
    SwiftArgument { label: name, value: value }
  end
  Ok(args)
end

fn decode_call(file :: String, entry :: Json) -> SwiftCall!String do
  Ok(SwiftCall {
    callee: decode_syntax(file, Json.object_get(entry, "callee")?)?,
    span: decode_span(file, Json.object_get(entry, "span")?)?,
    arguments: decode_arguments(file, Json.object_get(entry, "arguments")?)?
  })
end

fn span_key(span :: SourceSpan) -> Int do
  span.start_byte * 524289 + span.end_byte
end

fn declared_names(facts :: Json) -> Set<String>!String do
  let declarations = json_items(Json.object_get(facts, "declarations")?)?
  let names = for declaration in declarations do
    let name = Json.object_get(declaration, "name")?
    let local = if Json.is_null(name) do
      ""
    else
      text_field(name, "text")?
    end
    let parameters = for parameter in json_items(Json.object_get(declaration, "parameters")?)? do
      text_field(Json.object_get(parameter, "name")?, "text")?
    end
    List.append(parameters, local)
  end
  Ok(Set.from_list(List.flatten(names)))
end

pub fn decode_file_facts(file :: String, input :: Bytes) -> SwiftFileFacts!String do
  let facts = Json.parse(Bytes.to_utf8(input)?)?
  if text_field(facts, "language")? != "swift" do
    return Err("expected Swift FileFacts")
  end
  let version = int_field(facts, "extractor_version")?
  if version != 1 && version != 2 do
    return Err("unsupported Swift FileFacts version")
  end
  let calls = for entry in json_items(Json.object_get(facts, "calls")?)? do
    decode_call(file, entry)?
  end
  let by_span = Map.from_list(for site in calls do
    (span_key(site.span), site)
  end)
  let names = declared_names(facts)?
  Ok(SwiftFileFacts {
    file: file,
    has_errors: Json.as_bool(Json.object_get(facts, "has_syntax_errors")?)?,
    calls: calls,
    calls_by_span: by_span,
    constants: Json.object_get(facts, "string_constants")?,
    shadows_string: Set.contains(names, "String"),
    shadows_swift: Set.contains(names, "Swift")
  })
end

pub fn argument_at(site :: SwiftCall, index :: Int) -> SwiftArgument!String do
  if index < 0 || index >= List.length(site.arguments) do
    return Err("Swift message argument is absent")
  end
  Ok(List.get(site.arguments, index))
end

pub fn nested_call(facts :: SwiftFileFacts, value :: SwiftSyntax) -> Option<SwiftCall> do
  let key = span_key(value.span)
  if Map.has_key(facts.calls_by_span, key) do
    Some(Map.get(facts.calls_by_span, key))
  else
    None
  end
end

pub fn constant_value(facts :: SwiftFileFacts, declaration :: Int) -> Option<SwiftSyntax>!String do
  if facts.has_errors do
    return Ok(None)
  end
  let count = Json.array_length(facts.constants)?
  for index in 0..count do
    let constant = Json.array_get(facts.constants, index)?
    if int_field(constant, "declaration")? == declaration do
      return Ok(Some(decode_syntax(facts.file, Json.object_get(constant, "value")?)?))
    end
  end
  Ok(None)
end
