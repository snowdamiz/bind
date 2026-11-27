from Kinds.Series.Series import SeriesArithmetic, SeriesFormulaTerm

fn operation(op :: String) -> SeriesFormulaTerm do
  let kind = case op do
    "+" -> SeriesArithmetic.Add
    "-" -> SeriesArithmetic.Subtract
    "*" -> SeriesArithmetic.Multiply
    _ -> SeriesArithmetic.Divide
  end
  SeriesFormulaTerm.Operation(kind)
end

fn precedence(op :: String) -> Int do
  case op do
    "+" -> 1
    "-" -> 1
    "*" -> 2
    "/" -> 2
    _ -> 0
  end
end

fn atom(tokens :: List<String>) -> (List<SeriesFormulaTerm>, List<String>)!String do
  case tokens do
    [] -> Err("Expected an operand in the series formula.")
    "(" :: rest ->
      let (terms, remaining) = expression(rest, 1)?
      case remaining do
        ")" :: tail -> Ok((terms, tail))
        _ -> Err("Expected a closing parenthesis in the series formula.")
      end
    "-" :: word :: rest ->
      let (terms, _) = literal(word, rest)?
      Ok(([SeriesFormulaTerm.Constant(0.0)] ++ terms ++ [operation("-")], rest))
    word :: rest -> literal(word, rest)
  end
end

fn literal(word :: String,
  tail :: List<String>) -> (List<SeriesFormulaTerm>, List<String>)!String do
  if Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, word) do
    return Ok(([SeriesFormulaTerm.MeasureRef(word)], tail))
  end
  if Regex.is_match(~r/\A(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/, word) do
    let number = Option.ok_or(String.to_float(word), "Invalid series formula number.")?
    return Ok(([SeriesFormulaTerm.Constant(number)], tail))
  end
  Err("Expected a measure name or number in the series formula.")
end

fn binary(terms :: List<SeriesFormulaTerm>,
  tokens :: List<String>,
  minimum :: Int) -> (List<SeriesFormulaTerm>, List<String>)!String do
  case tokens do
    op :: rest when precedence(op) >= minimum ->
      let (rhs, tail) = expression(rest, precedence(op) + 1)?
      binary(terms ++ rhs ++ [operation(op)], tail, minimum)
    _ -> Ok((terms, tokens))
  end
end

fn expression(tokens :: List<String>,
  minimum :: Int) -> (List<SeriesFormulaTerm>, List<String>)!String do
  let (terms, tail) = atom(tokens)?
  binary(terms, tail, minimum)
end

pub fn decode_formula(text :: String) -> List<SeriesFormulaTerm>!String do
  if String.length(text) > 256 do
    return Err("Series formulas may contain at most 256 characters.")
  end
  let separated = Regex.replace(~r/([()+*\/-])/, text, " $1 ")
  let tokens = List.filter(Regex.split(~r/\s+/, separated), fn token -> token != "" end)
  if List.length(tokens) > 64 do
    return Err("Series formulas may contain at most 64 tokens.")
  end
  let (terms, remaining) = expression(tokens, 1)?
  if List.length(remaining) > 0 do
    return Err("Invalid series formula.")
  end
  Ok(terms)
end
