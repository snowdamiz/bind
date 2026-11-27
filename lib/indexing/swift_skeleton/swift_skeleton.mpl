from SwiftFacts import (
  SwiftFileFacts,
  SwiftSyntax,
  SourceSpan,
  SwiftCall,
  argument_at,
  nested_call,
  json_items,
  decode_syntax
)
from SwiftLiterals import Interpolation, LiteralPiece, literal_pieces, static_string
from SwiftPrintf import Conversion, FormatPiece, format_pieces

pub type MessageStyle do
  TextMessage
  OsLogger
  SwiftLog
  Printf
  OsLogPrintf
end

pub type SwiftSegment do
  Lit(String)
  HoleRef(Int)
end deriving(Eq, Debug)

pub type Completeness do
  Full
  Partial
  Opaque
end deriving(Eq, Debug)

pub struct SwiftHole do
  n :: Int
  expr :: String
  span :: SourceSpan
  origin :: String
  name_hint :: Option<String>
  type_hint :: Option<String>
  class_hint :: Option<String>
  privacy :: Option<String>
  may_mask :: Bool
end

pub struct SwiftPayloadKey do
  key :: String
  key_span :: SourceSpan
  expr :: String
  span :: SourceSpan
  type_hint :: Option<String>
end

pub struct SwiftMessageSkeleton do
  call_span :: SourceSpan
  message_span :: SourceSpan
  message_expr :: String
  segments :: List<SwiftSegment>
  holes :: List<SwiftHole>
  payload_keys :: List<SwiftPayloadKey>
  completeness :: Completeness
end

pub struct WrapperFrame do
  before :: List<Part>
  suffix :: List<Part>
  parameter :: SwiftHole
end

pub type Part do
  Fixed(String)
  Read(SwiftHole)
end

fn hint(kind :: String) -> Option<String> do
  case kind do
    "integer_literal" -> Some("int")
    "real_literal" -> Some("float")
    "boolean_literal" -> Some("bool")
    "line_string_literal" | "multi_line_string_literal" | "raw_string_literal" -> Some("string")
    _ -> None
  end
end

fn make_hole(value :: SwiftSyntax,
  origin :: String,
  type_hint :: Option<String>,
  class_hint :: Option<String>,
  privacy :: Option<String>,
  may_mask :: Bool) -> SwiftHole do
  let name = if value.kind == "simple_identifier" do
    Some(value.text)
  else
    None
  end
  SwiftHole {
    n: 0,
    expr: value.text,
    span: value.span,
    origin: origin,
    name_hint: name,
    type_hint: type_hint,
    class_hint: class_hint,
    privacy: privacy,
    may_mask: may_mask
  }
end

fn standard_string(facts :: SwiftFileFacts, site :: SwiftCall) -> Bool do
  case site.callee.text do
    "String" -> !facts.shadows_string
    "Swift.String" -> !facts.shadows_swift
    _ -> false
  end
end

fn default_description(facts :: SwiftFileFacts, value :: SwiftSyntax) -> Bool do
  if value.kind == "dictionary_literal" || value.kind == "array_literal" do
    return true
  end
  case nested_call(facts, value) do
    Some(site) when standard_string(facts, site) ->
      case site.arguments do
        [arg] -> arg.label == "describing" || arg.label == "reflecting"
        _ -> false
      end
    _ -> false
  end
end

fn unknown_rendering(facts :: SwiftFileFacts, value :: SwiftSyntax) -> Bool do
  default_description(facts, value)
    || List.contains(["call_expression", "constructor_expression", "macro_invocation"], value.kind)
    || Regex.is_match(~r/(?:\A|\.)(?:error|err)(?:\.(?:message|localizedDescription))?\z|\blocalizedDescription\z/i,
      value.text)
end

fn interpolation(facts :: SwiftFileFacts, item :: Interpolation, os_logger :: Bool) -> Part do
  let privacy_args = List.filter(item.arguments, fn arg -> arg.label == "privacy" end)
  let privacy = case privacy_args do
    [arg] when os_logger -> Some(arg.value.text)
    _ -> None
  end
  let values = List.filter(item.arguments, fn arg -> arg.label == "" end)
  case values do
    [arg] ->
      let value = arg.value
      let type_hint = hint(value.kind)
      let origin = if unknown_rendering(facts, value) do
        "opaque"
      else
        "interpolation"
      end
      let class_hint = if default_description(facts, value) do
        Some("rest")
      else
        None
      end
      let may_mask = os_logger
        && privacy != Some(".public")
        && (Option.is_some(privacy) || type_hint == None || type_hint == Some("string"))
      Read(make_hole(value, origin, type_hint, class_hint, privacy, may_mask))
    _ ->
      let value = SwiftSyntax { kind: "", text: item.source, span: item.span, swift: None }
      Read(make_hole(value, "opaque", None, None, privacy, os_logger && privacy != Some(".public")))
  end
end

fn opaque_part(facts :: SwiftFileFacts, message :: SwiftSyntax, style :: MessageStyle) -> Part do
  let class_hint = if default_description(facts, message) do
    Some("rest")
  else
    None
  end
  Read(make_hole(message, "opaque", None, class_hint, None, style == OsLogger))
end

fn reconstruct_literal(facts :: SwiftFileFacts,
  message :: SwiftSyntax,
  style :: MessageStyle) -> List<Part>!String do
  let pieces = literal_pieces(message)?
  Ok(List.map(pieces,
    fn piece do
      case piece do
        Text(text) -> Fixed(text)
        Embedded(item) -> interpolation(facts, item, style == OsLogger)
      end
    end))
end

fn format_hole(conversion :: Conversion, value :: SwiftSyntax, os_log :: Bool) -> Part do
  let (type_hint, class_hint) = case conversion.code do
    "d" | "u" | "i" -> (Some("int"), Some("int"))
    "f" | "e" | "g" -> (Some("float"), Some("float"))
    "x" -> (None, Some("hex"))
    _ -> (Some("string"), None)
  end
  let may_mask = os_log
    && conversion.privacy != Some(".public")
    && (Option.is_some(conversion.privacy) || type_hint == Some("string"))
  Read(make_hole(value, "format_arg", type_hint, class_hint, conversion.privacy, may_mask))
end

fn is_format_hole(piece :: FormatPiece) -> Bool do
  case piece do
    FormatHole(_) -> true
    _ -> false
  end
end

fn format_expression(pattern :: SwiftSyntax,
  values :: List<SwiftSyntax>,
  os_log :: Bool) -> List<Part>!String do
  let pieces = format_pieces(static_string(pattern)?, os_log)?
  let conversions = for (index, piece) in List.enumerate(pieces) when is_format_hole(piece) do
    (index, piece)
  end
  let positions = for (_, piece) in conversions do
    case piece do
      FormatHole(spec) -> Option.is_some(spec.argument_index)
      _ -> false
    end
  end
  if List.contains(positions, true) && List.contains(positions, false) do
    return Err("mixed Swift format positions")
  end
  let ordinals = Map.from_list(for (ordinal, (index, _)) in List.enumerate(conversions) do
    (index, ordinal)
  end)
  let parts = for (index, piece) in List.enumerate(pieces) do
    case piece do
      FormatText(text) -> Fixed(text)
      FormatHole(spec) ->
        let position = case spec.argument_index do
          Some(explicit) -> explicit
          None -> Map.get(ordinals, index)
        end
        if position >= List.length(values) do
          return Err("missing Swift format argument")
        end
        format_hole(spec, List.get(values, position), os_log)
    end
  end
  Ok(parts)
end

fn formatted_call(site :: SwiftCall,
  message_index :: Int,
  pattern :: SwiftSyntax,
  os_log :: Bool,
  control_labels :: List<String>) -> List<Part>!String do
  let args = List.drop(site.arguments, message_index + 1)
  if List.any(args, fn arg -> arg.label != "" && !List.contains(control_labels, arg.label) end) do
    return Err("unsupported Swift format arguments")
  end
  let values = List.map(List.filter(args, fn arg -> arg.label == "" end), fn arg -> arg.value end)
  format_expression(pattern, values, os_log)
end

fn referenced_value(message :: SwiftSyntax,
  resolved_constant :: Option<SwiftSyntax>) -> SwiftSyntax do
  case resolved_constant do
    Some(value) when message.kind == "simple_identifier"
      || message.kind == "navigation_expression" ->
      value
    _ -> message
  end
end

fn message_parts(facts :: SwiftFileFacts,
  site :: SwiftCall,
  message_index :: Int,
  message :: SwiftSyntax,
  style :: MessageStyle,
  resolved_constant :: Option<SwiftSyntax>) -> List<Part>!String do
  let value = referenced_value(message, resolved_constant)
  if style == OsLogPrintf || style == Printf do
    let os_log = style == OsLogPrintf
    let labels = if os_log do
      ["log", "type", "dso"]
    else
      []
    end
    return formatted_call(site, message_index, value, os_log, labels)
  end
  if value.span != message.span do
    return Ok([Fixed(static_string(value)?)])
  end
  case nested_call(facts, message) do
    Some(nested) when standard_string(facts, nested) ->
      let pattern = argument_at(nested, 0)?
      if pattern.label == "format" do
        formatted_call(nested,
          0,
          referenced_value(pattern.value, resolved_constant),
          false,
          ["locale"])
      else
        Err("unsupported Swift String initializer")
      end
    _ -> reconstruct_literal(facts, message, style)
  end
end

fn metadata(site :: SwiftCall, style :: MessageStyle) -> List<SwiftPayloadKey>!String do
  if style != SwiftLog do
    return Ok([])
  end
  let args = List.filter(site.arguments, fn arg -> arg.label == "metadata" end)
  let shape = case args do
    [arg] ->
      case arg.value.swift do
        Some(value) -> value
        None -> return Ok([])
      end
    _ -> return Ok([])
  end
  if Json.as_string(Json.object_get(shape, "shape")?)? != "dictionary" do
    return Ok([])
  end
  let entries = for entry in json_items(Json.object_get(shape, "entries")?)? do
    let key = decode_syntax(site.span.file, Json.object_get(entry, "key")?)?
    let value = decode_syntax(site.span.file, Json.object_get(entry, "value")?)?
    case static_string(key) do
      Ok(name) ->
        [
          SwiftPayloadKey {
            key: name,
            key_span: key.span,
            expr: value.text,
            span: value.span,
            type_hint: hint(value.kind)
          }
        ]
      Err(_) -> []
    end
  end
  Ok(List.flatten(entries))
end

fn nonempty(part :: Part) -> Bool do
  case part do
    Fixed(text) -> text != ""
    Read(_) -> true
  end
end

fn is_literal(part :: Part) -> Bool do
  case part do
    Fixed(_) -> true
    _ -> false
  end
end

fn number_hole(hole :: SwiftHole, index :: Int, next :: Option<Part>) -> SwiftHole do
  let class_hint = if hole.class_hint == Some("rest") || hole.class_hint == Some("until") do
    case next do
      Some(Fixed(_)) -> Some("until")
      Some(Read(_)) -> None
      None -> Some("rest")
    end
  else
    hole.class_hint
  end
  SwiftHole {
    n: index,
    expr: hole.expr,
    span: hole.span,
    origin: hole.origin,
    name_hint: hole.name_hint,
    type_hint: hole.type_hint,
    class_hint: class_hint,
    privacy: hole.privacy,
    may_mask: hole.may_mask
  }
end

fn literal_run(parts :: List<Part>, start :: Int, stop :: Int) -> List<SwiftSegment> do
  let text = String.join(for index in start..stop do
      case List.get(parts, index) do
        Fixed(value) -> value
        Read(_) -> ""
      end
    end,
    "")
  if text == "" do
    []
  else
    [Lit(text)]
  end
end

fn opaque_hole(part :: Part) -> Bool do
  case part do
    Read(hole) -> hole.origin == "opaque"
    _ -> false
  end
end

fn masking_hole(part :: Part) -> Bool do
  case part do
    Read(hole) -> hole.may_mask
    _ -> false
  end
end

fn compile(site :: SourceSpan,
  message :: SwiftSyntax,
  input :: List<Part>,
  keys :: List<SwiftPayloadKey>) -> SwiftMessageSkeleton do
  let visible = List.filter(input, fn part -> nonempty(part) end)
  let unknown = List.any(visible, fn part -> opaque_hole(part) end)
  let literal = List.any(visible, fn part -> is_literal(part) end)
  let parts = if unknown && !literal && List.length(visible) > 1 do
    let mask = List.any(visible, fn part -> masking_hole(part) end)
    [Read(make_hole(message, "opaque", None, None, None, mask))]
  else
    visible
  end
  let count = List.length(parts)
  let reads = for (index, part) in List.enumerate(parts) when !is_literal(part) do
    (index, part)
  end
  let holes = List.flatten(for (number, (index, part)) in List.enumerate(reads) do
    case part do
      Fixed(_) -> []
      Read(hole) ->
        let next = if index + 1 < count do
          Some(List.get(parts, index + 1))
        else
          None
        end
        List.append([], number_hole(hole, number, next))
    end
  end)
  let prefixes = for (number, (index, _)) in List.enumerate(reads) do
    let start = if number == 0 do
      0
    else
      Tuple.first(List.get(reads, number - 1)) + 1
    end
    literal_run(parts, start, index) ++ [HoleRef(number)]
  end
  let suffix_start = if List.length(reads) == 0 do
    0
  else
    Tuple.first(List.get(reads, List.length(reads) - 1)) + 1
  end
  let segments = List.flatten(prefixes) ++ literal_run(parts, suffix_start, count)
  let completeness = if !unknown do
    Full
  else if literal do
    Partial
  else
    Opaque
  end
  SwiftMessageSkeleton {
    call_span: site,
    message_span: message.span,
    message_expr: message.text,
    segments: (if count == 0 do
      [Lit("")]
    else
      segments
    end),
    holes: holes,
    payload_keys: keys,
    completeness: completeness
  }
end

pub fn reconstruct_swift(facts :: SwiftFileFacts,
  site_index :: Int,
  message_index :: Int,
  style :: MessageStyle,
  resolved_constant :: Option<SwiftSyntax>) -> SwiftMessageSkeleton!String do
  if site_index < 0 || site_index >= List.length(facts.calls) do
    return Err("Swift call is absent")
  end
  let site = List.get(facts.calls, site_index)
  let message = argument_at(site, message_index)?.value
  if facts.has_errors do
    return Ok(compile(site.span, message, [opaque_part(facts, message, style)], []))
  end
  let parts = case message_parts(facts, site, message_index, message, style, resolved_constant) do
    Ok(parts) -> parts
    Err(_) -> [opaque_part(facts, message, style)]
  end
  let keys = metadata(site, style)?
  Ok(compile(site.span, message, parts, keys))
end

fn as_parts(skeleton :: SwiftMessageSkeleton) -> List<Part> do
  List.map(skeleton.segments,
    fn segment do
      case segment do
        Lit(text) -> Fixed(text)
        HoleRef(index) -> Read(List.get(skeleton.holes, index))
      end
    end)
end

pub fn wrapper_frame(skeleton :: SwiftMessageSkeleton,
  parameter_use :: SourceSpan) -> WrapperFrame!String do
  let references = List.filter(skeleton.holes, fn hole -> hole.span == parameter_use end)
  case references do
    [parameter] when Option.is_some(parameter.name_hint) ->
      if List.length(List.filter(skeleton.holes,
        fn hole -> hole.name_hint == parameter.name_hint end)) != 1 do
        return Err("wrapper must forward its parameter once")
      end
      let index = Option.ok_or(List.find(List.enumerate(skeleton.segments),
          fn((_, segment)) -> segment == HoleRef(parameter.n) end),
        "frame parameter segment is absent")?
      let parts = as_parts(skeleton)
      let split = Tuple.first(index)
      Ok(WrapperFrame {
        before: List.take(parts, split),
        suffix: List.drop(parts, split + 1),
        parameter: parameter
      })
    _ -> Err("wrapper must forward its parameter once")
  end
end

pub fn apply_frame(skeleton :: SwiftMessageSkeleton,
  frame :: WrapperFrame) -> SwiftMessageSkeleton do
  let source = SwiftSyntax {
    kind: "",
    text: skeleton.message_expr,
    span: skeleton.message_span,
    swift: None
  }
  let message = if frame.parameter.may_mask do
    # Privacy applies to the forwarded String as a whole.
    [Read(make_hole(source, "opaque", Some("string"), Some("rest"), frame.parameter.privacy, true))]
  else
    as_parts(skeleton)
  end
  compile(skeleton.call_span,
    source,
    frame.before ++ message ++ frame.suffix,
    skeleton.payload_keys)
end
