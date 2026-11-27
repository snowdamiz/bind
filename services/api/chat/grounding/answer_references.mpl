pub type AnswerCell do
  NumberCell(String)
  TextCell(String)
  BooleanCell(Bool)
  NullCell
end

pub struct ExecutedAnswerResult do
  thread_id :: String
  result_id :: String
  rows :: List<Map<String, AnswerCell>>
end

pub struct AnswerBinding do
  result_id :: String
  column :: String
  row :: Int
  value :: AnswerCell
end

pub struct BoundAnswerValue do
  text :: String
  sources :: List<AnswerBinding>
end

struct Operand do
  cell :: AnswerCell
  sources :: List<AnswerBinding>
end

fn finite(value :: Float) -> Bool do
  value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308
end

fn number(cell :: AnswerCell) -> Float!String do
  case cell do
    NumberCell(text) ->
      case String.to_float(text) do
        Some(value) when finite(value) ->
          if (value < -9007199254740991.0 || value > 9007199254740991.0)
            && Regex.is_match(~r/\A-?[0-9]+\z/, text) do
            return Err("formula_integer_out_of_range")
          end
          Ok(value)
        _ -> Err("number_out_of_range")
      end
    _ -> Err("number_required")
  end
end

fn valid_cell(cell :: AnswerCell) -> Bool do
  case cell do
    NumberCell(text) ->
      String.length(text) <= 128
        && Regex.is_match(~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/, text)
    TextCell(text) ->
      Bytes.length(Bytes.from_utf8(text)) <= 2048 && !Regex.is_match(~r/[\p{Cc}\p{Cf}]/, text)
    _ -> true
  end
end

fn resolve(results :: List<ExecutedAnswerResult>,
  thread_id :: String,
  result_id :: String,
  column :: String,
  row :: Int) -> Operand!String do
  let matches = List.filter(results,
    fn result -> result.thread_id == thread_id && result.result_id == result_id end)
  case matches do
    [result] when row < List.length(result.rows) && row < 50 ->
      let cells = List.get(result.rows, row)
      if !Map.has_key(cells, column) do
        return Err("reference_unavailable")
      end
      let value = Map.get(cells, column)
      if !valid_cell(value) do
        return Err("invalid_result_cell")
      end
      Ok(Operand {
        cell: value,
        sources: [AnswerBinding { result_id: result_id, column: column, row: row, value: value }]
      })
    _ -> Err("reference_unavailable")
  end
end

fn without_first(text :: String) -> String do
  String.trim_start(String.slice(text, 1, String.length(text)))
end

fn precedence(operator :: String) -> Int do
  case operator do
    "+" -> 1
    "-" -> 1
    "*" -> 2
    "/" -> 2
    _ -> 0
  end
end

fn combine(left :: Operand, operator :: String, right :: Operand) -> Operand!String do
  let a = number(left.cell)?
  let b = number(right.cell)?
  let value = case operator do
    "+" -> a + b
    "-" -> a - b
    "*" -> a * b
    "/" when b != 0.0 -> a / b
    _ -> return Err("invalid_division")
  end
  if !finite(value) do
    return Err("formula_out_of_range")
  end
  let sources = left.sources ++ right.sources
  if List.length(sources) > 32 do
    return Err("formula_limit")
  end
  Ok(Operand { cell: NumberCell(Float.to_string(value)), sources: sources })
end

fn primary(results :: List<ExecutedAnswerResult>,
  thread_id :: String,
  expression :: String,
  depth :: Int) -> (Operand, String)!String do
  if depth > 32 do
    return Err("formula_limit")
  end
  if String.starts_with(expression, "(") do
    let (value, trailing) = parse_expression(results,
      thread_id,
      without_first(expression),
      1,
      depth + 1)?
    if !String.starts_with(trailing, ")") do
      return Err("invalid_reference")
    end
    return Ok((value, without_first(trailing)))
  end
  let parts = Option.ok_or(Regex.captures(~r/\A(r[1-9][0-9]{0,8})\.([A-Za-z_][A-Za-z0-9_]{0,63})\[(0|[1-9][0-9]?)\][ \t]*(.*)\z/,
      expression),
    "invalid_reference")?
  let row = Option.ok_or(String.to_int(List.get(parts, 3)), "invalid_reference")?
  let value = resolve(results, thread_id, List.get(parts, 1), List.get(parts, 2), row)?
  Ok((value, List.get(parts, 4)))
end

fn terms(results :: List<ExecutedAnswerResult>,
  thread_id :: String,
  left :: Operand,
  rest :: String,
  minimum :: Int,
  depth :: Int) -> (Operand, String)!String do
  let operator = String.slice(rest, 0, 1)
  let priority = precedence(operator)
  if priority < minimum do
    return Ok((left, rest))
  end
  let (right, trailing) = parse_expression(results,
    thread_id,
    without_first(rest),
    priority + 1,
    depth + 1)?
  let value = combine(left, operator, right)?
  terms(results, thread_id, value, trailing, minimum, depth)
end

fn parse_expression(results :: List<ExecutedAnswerResult>,
  thread_id :: String,
  expression :: String,
  minimum :: Int,
  depth :: Int) -> (Operand, String)!String do
  let (left, rest) = primary(results, thread_id, expression, depth)?
  terms(results, thread_id, left, rest, minimum, depth)
end

fn whole_digits(digits :: String) -> String do
  let count = String.length(digits)
  if count <= 3 do
    return digits
  end
  whole_digits(String.slice(digits, 0, count - 3)) <> "," <> String.slice(digits, count - 3, count)
end

fn increment_digits(digits :: String, end_at :: Int, carry :: Int) -> String do
  if end_at == 0 do
    return "1" <> String.repeat("0", carry)
  end
  let last = String.slice(digits, end_at - 1, end_at)
  if last == "9" do
    return increment_digits(digits, end_at - 1, carry + 1)
  end
  let digit = Option.unwrap_or(String.to_int(last), 0) + 1
  String.slice(digits, 0, end_at - 1) <> "#{digit}" <> String.repeat("0", carry)
end

fn cents(cell :: AnswerCell, shift :: Int) -> (String, String)!String do
  let value = case cell do
    NumberCell(value) -> value
    _ -> return Err("number_required")
  end
  let parts = Option.ok_or(Regex.captures(~r/\A(-?)([0-9]+)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/,
      value),
    "invalid_result_cell")?
  let whole = List.get(parts, 2)
  let digits = whole <> List.get(parts, 3)
  let exponent_text = List.get(parts, 4)
  let exponent = if exponent_text == "" do
    0
  else
    Option.ok_or(String.to_int(exponent_text), "format_out_of_range")?
  end
  if exponent < -10000 || exponent > 256 do
    return Err("format_out_of_range")
  end
  let width = String.length(whole) + exponent + shift + 2
  if width > 256 do
    return Err("format_out_of_range")
  end
  let count = String.length(digits)
  let truncated = if width <= 0 do
    "0"
  else if width >= count do
    digits <> String.repeat("0", width - count)
  else
    String.slice(digits, 0, width)
  end
  let rounded = if width >= 0
    && width < count
    && Regex.is_match(~r/[5-9]/, String.slice(digits, width, width + 1)) do
    increment_digits(truncated, String.length(truncated), 0)
  else
    truncated
  end
  let trimmed = Regex.replace(~r/\A0+/, rounded, "")
  let sign = if trimmed == "" do
    ""
  else
    List.get(parts, 1)
  end
  Ok((sign, String.repeat("0", 3 - String.length(trimmed)) <> trimmed))
end

fn fixed(cell :: AnswerCell,
  shift :: Int,
  force_cents :: Bool,
  prefix :: String,
  suffix :: String) -> String!String do
  let (sign, rounded) = cents(cell, shift)?
  let length = String.length(rounded)
  let whole = whole_digits(String.slice(rounded, 0, length - 2))
  let fraction = String.slice(rounded, length - 2, length)
  let tail = if fraction == "00" && !force_cents do
    ""
  else if String.ends_with(fraction, "0") && !force_cents do
    "." <> String.slice(fraction, 0, 1)
  else
    ".#{fraction}"
  end
  Ok(sign <> prefix <> whole <> tail <> suffix)
end

fn formatted(cell :: AnswerCell, format :: String) -> String!String do
  case format do
    "" ->
      case cell do
        NumberCell(text) -> Ok(text)
        TextCell(text) -> Ok(text)
        BooleanCell(value) -> Ok(if value do
          "true"
        else
          "false"
        end)
        NullCell -> Ok("unavailable")
      end
    "number" ->
      case cell do
        NumberCell(text) -> Ok(text)
        _ -> Err("number_required")
      end
    "currency_usd" -> fixed(cell, 0, true, "$", "")
    "percent" -> fixed(cell, 2, false, "", "%")
    "duration_ms" -> fixed(cell, 0, false, "", " ms")
    "bytes" -> fixed(cell, 0, false, "", " B")
    _ -> Err("invalid_reference_format")
  end
end

pub fn bind_answer_expression(results :: List<ExecutedAnswerResult>,
  thread_id :: String,
  expression :: String) -> BoundAnswerValue!String do
  if Bytes.length(Bytes.from_utf8(expression)) > 1024 || Regex.is_match(~r/[\r\n]/, expression) do
    return Err("formula_limit")
  end
  let (formula, format) = case String.split(expression, "|") do
    [formula] -> (formula, "")
    [formula, format] when String.trim(format) != "" -> (formula, String.trim(format))
    _ -> return Err("invalid_reference_format")
  end
  let (value, remainder) = parse_expression(results, thread_id, String.trim(formula), 1, 0)?
  if remainder != "" do
    return Err("invalid_reference")
  end
  let text = formatted(value.cell, format)?
  Ok(BoundAnswerValue { text: text, sources: value.sources })
end
