from RecordJson import (
  JsonValue,
  parse_json_value
)
from ParserRuntime.Address import mask_ip
from ParserRuntime.Cursor import (
  number_end,
  scan_input
)
from ParserRuntime.Scan import (
  Capture,
  token_category
)
from ParserRuntime.Timestamp import calendar_time
from ParserRuntime.Value import (
  integer_token,
  json_integer,
  optional_string,
  property,
  required,
  strict_int,
  string,
  string_property
)

pub type FieldType do
  StringType
  IntType
  FloatType
  BoolType
  TimestampType
  EnumType
  JsonType
end

pub type FieldValue do
  StringValue(String)
  IntValue(Int)
  FloatValue(Float)
  BoolValue(Bool)
  TimestampValue(Int)
  EnumValue(String)
  JsonField(JsonValue)
end

pub type FieldResult do
  Parsed(FieldValue)
  ParseFailure(String)
  Redacted(String)
  Missing
  Dropped
end

pub struct ParserContext do
  syslog_year :: Int
  hash_keys :: Option<(Bytes, Bytes)>
end

pub fn default_context() -> ParserContext do
  ParserContext { syslog_year: 1970, hash_keys: None }
end

pub type Transform do
  Cast(FieldType)
  Multiply(Float)
  Divide(Float)
  ConvertUnit(Float)
  ParseTime(String)
  Lower
  EnumMap(JsonValue, Option<String>)
  Hash(String)
  MaskToken(String)
  MaskIp
  Drop
end

pub fn field_type(name :: String) -> FieldType!String do
  case name do
    "string" -> Ok(StringType)
    "int" -> Ok(IntType)
    "float" -> Ok(FloatType)
    "bool" -> Ok(BoolType)
    "timestamp" -> Ok(TimestampType)
    "enum" -> Ok(EnumType)
    "json" -> Ok(JsonType)
    _ -> Err("unknown field type")
  end
end

fn factor(name :: String) -> (String, Float)!String do
  case name do
    "ns" -> Ok(("time", 1.0))
    "us" -> Ok(("time", 1000.0))
    "ms" -> Ok(("time", 1000000.0))
    "s" -> Ok(("time", 1000000000.0))
    "m" -> Ok(("time", 60000000000.0))
    "h" -> Ok(("time", 3600000000000.0))
    "d" -> Ok(("time", 86400000000000.0))
    "B" -> Ok(("bytes", 1.0))
    "KB" -> Ok(("bytes", 1000.0))
    "MB" -> Ok(("bytes", 1000000.0))
    "GB" -> Ok(("bytes", 1000000000.0))
    "TB" -> Ok(("bytes", 1000000000000.0))
    "KiB" -> Ok(("bytes", 1024.0))
    "MiB" -> Ok(("bytes", 1048576.0))
    "GiB" -> Ok(("bytes", 1073741824.0))
    "TiB" -> Ok(("bytes", 1099511627776.0))
    _ -> Err("unknown unit")
  end
end

fn scale(value :: JsonValue) -> Transform!String do
  case (property(value, "mul"), property(value, "div")) do
    (Some(mul), None) ->
      let n = integer_token(mul)?
      if n == 0 do
        Err("zero scale multiplier")
      else
        Ok(Multiply(Float.from(n)))
      end
    (None, Some(divisor)) ->
      let n = integer_token(divisor)?
      if n == 0 do
        Err("zero scale divisor")
      else
        Ok(Divide(Float.from(n)))
      end
    _ -> Err("scale requires exactly one factor")
  end
end

fn unit(value :: JsonValue) -> Transform!String do
  let from_unit = string_property(value, "from")?
  let to_unit = string_property(value, "to")?
  let (source, mul) = factor(from_unit)?
  let (target, div) = factor(to_unit)?
  if source != target do
    return Err("mixed unit dimensions")
  end
  Ok(ConvertUnit(mul / div))
end

fn enum_map(value :: JsonValue) -> Transform!String do
  let mapping = required(value, "map")?
  let fallback = case property(value, "default") do
    Some(entry) ->
      let label = string(entry)?
      Some(label)
    None -> None
  end
  case mapping do
    JsonObject(entries) ->
      if List.length(entries) == 0 do
        return Err("empty enum map")
      end
      for entry in entries do
        let (_, label) = entry
        let text = string(label)?
        if text == "" do
          return Err("empty enum label")
        end
      end
      Ok(EnumMap(mapping, fallback))
    _ -> Err("expected enum map")
  end
end

fn parse_time_transform(value :: JsonValue) -> Transform!String do
  let format = optional_string(value, "format", "auto")?
  case format do
    "auto" -> Ok(ParseTime(format))
    "iso8601" -> Ok(ParseTime(format))
    "rfc3339" -> Ok(ParseTime(format))
    "rfc2822" -> Ok(ParseTime(format))
    "syslog" -> Ok(ParseTime(format))
    "apache" -> Ok(ParseTime(format))
    "unix_s" -> Ok(ParseTime(format))
    "unix_ms" -> Ok(ParseTime(format))
    "unix_us" -> Ok(ParseTime(format))
    "unix_ns" -> Ok(ParseTime(format))
    _ -> Err("unknown timestamp format")
  end
end

pub fn compile_transform(value :: JsonValue, pii :: String) -> Transform!String do
  let op = string_property(value, "op")?
  case op do
    "cast" ->
      let name = string_property(value, "to")?
      if name == "timestamp" || name == "enum" do
        return Err("invalid cast target")
      end
      let target = field_type(name)?
      Ok(Cast(target))
    "scale" -> scale(value)
    "unit" -> unit(value)
    "parse_time" -> parse_time_transform(value)
    "lower" -> Ok(Lower)
    "enum_map" -> enum_map(value)
    "hash" ->
      let fallback = if pii == "none" do
        "hash"
      else
        pii
      end
      let kind = optional_string(value, "kind", fallback)?
      Ok(Hash(kind))
    "mask" ->
      let mode = optional_string(value, "mode", "token")?
      case mode do
        "token" ->
          let kind = optional_string(value, "kind", "redacted")?
          Ok(MaskToken("<" <> kind <> ">"))
        "ip_prefix" -> Ok(MaskIp)
        _ -> Err("unknown mask mode")
      end
    "drop" -> Ok(Drop)
    _ -> Err("unknown transform")
  end
end

fn text_value(value :: FieldValue) -> String!String do
  case value do
    StringValue(text) -> Ok(text)
    EnumValue(text) -> Ok(text)
    _ -> Err("type_mismatch")
  end
end

fn finite(n :: Float) -> Float!String do
  if n - n == 0.0 do
    Ok(n)
  else
    Err("float_overflow")
  end
end

fn parse_float(text :: String) -> Float!String do
  let src = scan_input(text)
  if src.size == 0 || number_end(src, 0, src.size, true) != src.size do
    return Err("type_mismatch")
  end
  let n = Option.ok_or(String.to_float(text), "type_mismatch")?
  finite(n)
end

fn float_value(value :: FieldValue) -> Float!String do
  case value do
    FloatValue(n) -> Ok(n)
    IntValue(n) -> Ok(Float.from(n))
    StringValue(text) -> parse_float(text)
    JsonField(JsonNumber(text)) -> parse_float(text)
    _ -> Err("type_mismatch")
  end
end

fn float_to_int(n :: Float) -> Int!String do
  if n >= 9223372036854775808.0 || n < -9223372036854775808.0 do
    return Err("int_overflow")
  end
  let exact = Float.to_int(n)
  if Float.from(exact) == n do
    Ok(exact)
  else
    Err("type_mismatch")
  end
end

fn int_value(value :: FieldValue) -> Int!String do
  case value do
    IntValue(n) -> Ok(n)
    FloatValue(n) -> float_to_int(n)
    StringValue(text) -> strict_int(text)
    JsonField(JsonNumber(text)) -> json_integer(text)
    _ -> Err("type_mismatch")
  end
end

fn bool_value(value :: FieldValue) -> Bool!String do
  case value do
    BoolValue(b) -> Ok(b)
    IntValue(0) -> Ok(false)
    IntValue(1) -> Ok(true)
    StringValue(text) ->
      case String.to_lower(text) do
        "false" -> Ok(false)
        "true" -> Ok(true)
        "0" -> Ok(false)
        "1" -> Ok(true)
        _ -> Err("type_mismatch")
      end
    JsonField(JsonNumber(text)) ->
      case json_integer(text) do
        Ok(0) -> Ok(false)
        Ok(1) -> Ok(true)
        _ -> Err("type_mismatch")
      end
    _ -> Err("type_mismatch")
  end
end

fn string_cast(value :: FieldValue) -> String!String do
  case value do
    IntValue(n) -> Ok(Int.to_string(n))
    FloatValue(n) -> Ok(String.from(n))
    BoolValue(b) -> Ok(Json.encode_bool(b))
    TimestampValue(n) -> Ok(Int.to_string(n))
    JsonField(JsonNumber(text)) -> Ok(text)
    _ -> text_value(value)
  end
end

fn json_value(value :: FieldValue, explicit :: Bool) -> JsonValue!String do
  case value do
    JsonField(raw) -> Ok(raw)
    BoolValue(b) -> Ok(JsonBool(b))
    IntValue(n) -> Ok(JsonNumber(Int.to_string(n)))
    FloatValue(n) -> Ok(JsonNumber(String.from(n)))
    StringValue(text) ->
      if explicit do
        case parse_json_value(text) do
          Ok(raw) -> Ok(raw)
          Err(_) -> Err("invalid_json")
        end
      else
        Ok(JsonString(text))
      end
    _ -> Err("type_mismatch")
  end
end

fn unix_seconds(value :: FieldValue) -> Int!String do
  case int_value(value) do
    Ok(n) ->
      if n > 9223372036854775 || n < -9223372036854775 do
        return Err("invalid_time")
      end
      Ok(n * 1000)
    Err(_) ->
      case float_value(value) do
        Err(_) -> Err("invalid_time")
        Ok(seconds) ->
          let ms = seconds * 1000.0
          if ms >= 9223372036854775808.0 || ms < -9223372036854775808.0 do
            return Err("invalid_time")
          end
          Ok(Float.to_int(ms))
      end
  end
end

fn timestamp(value :: FieldValue, format :: String, context :: ParserContext) -> Int!String do
  case format do
    "unix_s" -> unix_seconds(value)
    "unix_ms" -> int_value(value)
    "unix_us" ->
      let n = int_value(value)?
      Ok(n / 1000)
    "unix_ns" ->
      let n = int_value(value)?
      Ok(n / 1000000)
    _ ->
      let text = text_value(value)?
      case calendar_time(text, format, context.syslog_year) do
        Ok(n) -> Ok(n)
        Err(_) -> Err("invalid_time")
      end
  end
end

fn default_timestamp(value :: FieldValue, context :: ParserContext) -> Int!String do
  case value do
    TimestampValue(n) -> Ok(n)
    IntValue(n) -> Ok(n)
    JsonField(JsonNumber(text)) -> json_integer(text)
    _ -> timestamp(value, "auto", context)
  end
end

fn convert(value :: FieldValue,
  target :: FieldType,
  context :: ParserContext,
  explicit :: Bool) -> FieldValue!String do
  case target do
    StringType ->
      let text = if explicit do
        string_cast(value)?
      else
        text_value(value)?
      end
      Ok(StringValue(text))
    IntType ->
      let n = case (value, explicit) do
        (BoolValue(true), true) -> 1
        (BoolValue(false), true) -> 0
        _ -> int_value(value)?
      end
      Ok(IntValue(n))
    FloatType ->
      let n = float_value(value)?
      Ok(FloatValue(n))
    BoolType ->
      let b = bool_value(value)?
      Ok(BoolValue(b))
    TimestampType ->
      let n = default_timestamp(value, context)?
      Ok(TimestampValue(n))
    EnumType ->
      let text = text_value(value)?
      Ok(EnumValue(text))
    JsonType ->
      let raw = json_value(value, explicit)?
      Ok(JsonField(raw))
  end
end

pub fn hmac_tag(text :: String,
  edge :: borrow SecretBytes,
  server :: borrow SecretBytes) -> String!String do
  let inner = case Crypto.hmac_sha256_tag(edge, Bytes.from_utf8(text)) do
    Ok(tag) -> tag
    Err(_) -> return Err("type_mismatch")
  end
  case Crypto.hmac_sha256_tag(server, inner) do
    Ok(tag) -> Ok(String.slice(Bytes.to_hex(tag), 0, 16))
    Err(_) -> Err("type_mismatch")
  end
end

fn hash_with_keys(text :: String, edge_bytes :: Bytes, server_bytes :: Bytes) -> String!String do
  let edge = case Secret.from_bytes(edge_bytes) do
    Ok(key) -> key
    Err(_) -> return Err("type_mismatch")
  end
  case Secret.from_bytes(server_bytes) do
    Ok(server) ->
      let tag = hmac_tag(text, edge, server)
      Secret.destroy(edge)
      Secret.destroy(server)
      tag
    Err(_) ->
      Secret.destroy(edge)
      Err("type_mismatch")
  end
end

fn hashed(value :: FieldValue, kind :: String, context :: ParserContext) -> String!String do
  let text = text_value(value)?
  let (edge, server) = Option.ok_or(context.hash_keys, "type_mismatch")?
  let tag = hash_with_keys(text, edge, server)?
  Ok("<" <> kind <> ":" <> tag <> ">")
end

fn apply_transform(value :: FieldValue,
  transform :: Transform,
  context :: ParserContext) -> FieldValue!String do
  case transform do
    Cast(target) ->
      case convert(value, target, context, true) do
        Err("type_mismatch") -> Err("cast_failed")
        result -> result
      end
    Multiply(factor) ->
      let n = float_value(value)?
      let result = finite(n * factor)?
      Ok(FloatValue(result))
    Divide(factor) ->
      let n = float_value(value)?
      let result = finite(n / factor)?
      Ok(FloatValue(result))
    ConvertUnit(factor) ->
      let n = float_value(value)?
      let result = finite(n * factor)?
      Ok(FloatValue(result))
    ParseTime(format) ->
      let n = timestamp(value, format, context)?
      Ok(TimestampValue(n))
    Lower ->
      let text = text_value(value)?
      Ok(StringValue(String.to_lower(text)))
    EnumMap(mapping, fallback) ->
      let text = text_value(value)?
      case property(mapping, text) do
        Some(entry) ->
          let label = string(entry)?
          Ok(EnumValue(label))
        None ->
          let label = Option.ok_or(fallback, "unmapped_enum")?
          Ok(EnumValue(label))
      end
    MaskIp ->
      let text = text_value(value)?
      case mask_ip(text) do
        Ok(masked) -> Ok(StringValue(masked))
        Err(_) -> Err("invalid_ip")
      end
    _ -> Err("type_mismatch")
  end
end

fn finish(converted :: FieldValue!String) -> FieldResult do
  case converted do
    Ok(value) -> Parsed(value)
    Err(reason) -> ParseFailure(reason)
  end
end

fn transform_fields(value :: FieldValue,
  target :: FieldType,
  pipeline :: List<Transform>,
  context :: ParserContext) -> FieldResult do
  if List.length(pipeline) == 0 do
    return finish(convert(value, target, context, false))
  end
  let op = List.head(pipeline)
  case op do
    Drop -> Dropped
    MaskToken(token) -> Redacted(token)
    Hash(kind) ->
      case hashed(value, kind, context) do
        Err(reason) -> ParseFailure(reason)
        Ok(token) -> token_field(token, target)
      end
    _ ->
      case apply_transform(value, op, context) do
        Err(reason) -> ParseFailure(reason)
        Ok(next) -> transform_fields(next, target, List.tail(pipeline), context)
      end
  end
end

fn token_field(token :: String, target :: FieldType) -> FieldResult do
  case target do
    StringType -> Parsed(StringValue(token))
    _ -> Redacted(token)
  end
end

fn structured_field(value :: FieldValue,
  target :: FieldType,
  pipeline :: List<Transform>,
  context :: ParserContext) -> FieldResult do
  if List.length(pipeline) == 0 do
    case (value, target) do
      (StringValue(_), IntType) -> return ParseFailure("type_mismatch")
      (StringValue(_), FloatType) -> return ParseFailure("type_mismatch")
      (StringValue(_), BoolType) -> return ParseFailure("type_mismatch")
      (StringValue(_), TimestampType) -> return ParseFailure("type_mismatch")
      (JsonField(JsonNumber(_)), BoolType) -> return ParseFailure("type_mismatch")
      _ -> ()
    end
  end
  transform_fields(value, target, pipeline, context)
end

fn parse_text_field(text :: String,
  target :: FieldType,
  pipeline :: List<Transform>,
  context :: ParserContext,
  structured :: Bool) -> FieldResult do
  case token_category(text) do
    1 -> Redacted(text)
    2 -> token_field(text, target)
    _ ->
      let value = StringValue(text)
      if structured do
        structured_field(value, target, pipeline, context)
      else
        transform_fields(value, target, pipeline, context)
      end
  end
end

pub fn parse_field(capture :: Capture,
  target :: FieldType,
  pipeline :: List<Transform>,
  context :: ParserContext) -> FieldResult do
  case capture do
    CapturedText(text) ->
      let result = parse_text_field(text, target, pipeline, context, false)
      case (result, List.length(pipeline) == 0) do
        (ParseFailure("type_mismatch"), true) -> ParseFailure("cast_failed")
        _ -> result
      end
    CapturedJson(text, raw) ->
      case target do
        StringType -> transform_fields(StringValue(text), target, pipeline, context)
        _ -> transform_fields(JsonField(raw), target, pipeline, context)
      end
    CapturedValue(JsonNull) -> Missing
    CapturedValue(JsonString(text)) -> parse_text_field(text, target, pipeline, context, true)
    CapturedValue(JsonBool(b)) -> structured_field(BoolValue(b), target, pipeline, context)
    CapturedValue(raw) -> structured_field(JsonField(raw), target, pipeline, context)
  end
end
