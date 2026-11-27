pub struct ModelSelect do
  sql :: String
  ctes :: List<String>
end

pub fn short_identifier(name :: String) -> Bool do
  Regex.is_match(~r/\A[A-Za-z0-9_]{1,128}\z/, name)
end

pub fn is_storage_name(name :: String) -> Bool do
  List.contains(["events", "template_counts_1m", "event_counts_1m", "system", "bind", "default"],
    String.to_lower(name))
end

fn identifier(token :: String) -> String!String do
  let quoted = String.starts_with(token, "`") || String.starts_with(token, "\"")
  let name = if quoted do
    String.slice(token, 1, String.length(token) - 1)
  else
    token
  end
  if !short_identifier(name) || (!quoted && Regex.is_match(~r/\A[0-9]/, name)) do
    return Err("logical SQL CTE requires a short identifier")
  end
  if is_storage_name(name) || String.to_lower(name) == "logs" do
    return Err("logical SQL CTE uses a reserved name")
  end
  Ok(name)
end

# ClickHouse prints identifier, alias, and single-quoted table name text unescaped
# and splits on LF. Admit only plain quoted identifiers and single-line, unescaped
# string literals without AST framing suffixes so a dump line cannot impersonate a node.
fn tokens(sql :: String) -> List<String>!String do
  let marker = "\u{001f}"
  if Regex.is_match(~r/[\x00-\x08\x0b-\x0c\x0e-\x1f\x7f]/, sql) do
    return Err("logical SQL contains an unsupported control character")
  end
  let framed = Regex.replace(
    ~r/(?:--|\/\/)[^\n]*|\/\*[^*\/]*\*\/|\/\*|\*\/|'(?:''|[^'\\\r\n])*'|`[A-Za-z0-9_]+`|"[A-Za-z0-9_]+"|[A-Za-z0-9_]+|[ \t\r\n]+|[-+*\/%.,()\[\]<>!=:?|&^]/,
    sql, marker <> "\u{0024}0" <> marker)
  let parts = for (index, part) in List.enumerate(String.split(framed, marker)) do
    if (index % 2 == 0 && part != "") || part == "/*" || part == "*/" do
      return Err("logical SQL contains an unsupported token or comment")
    end
    if String.starts_with(part, "'") && Regex.is_match(~r/ \((?:alias|children) /, part) do
      return Err("logical SQL string literal contains reserved AST framing")
    end
    part
  end
  Ok(List.filter(parts, fn part ->
    String.trim(part) != "" && !String.starts_with(part, "--")
      && !String.starts_with(part, "//") && !String.starts_with(part, "/*")
  end))
end

fn after_cte_body(parts :: List<String>, index :: Int, depth :: Int) -> Int!String do
  if index >= List.length(parts) || depth > 64 do
    return Err("unclosed or deeply nested logical SQL CTE")
  end
  case List.get(parts, index) do
    ")" when depth == 1 -> Ok(index + 1)
    ")" -> after_cte_body(parts, index + 1, depth - 1)
    "(" -> after_cte_body(parts, index + 1, depth + 1)
    _ -> after_cte_body(parts, index + 1, depth)
  end
end

# WITH element names are absent from the pinned dump. Read only the leading
# name AS (SELECT ...) headers and match each to an AST WithElement.
fn cte_names(parts :: List<String>, index :: Int, reversed :: List<String>) -> List<String>!String do
  if List.length(reversed) >= 32 || index + 4 >= List.length(parts)
    || String.to_lower(List.get(parts, index + 1)) != "as"
    || List.get(parts, index + 2) != "("
    || String.to_lower(List.get(parts, index + 3)) != "select" do
    return Err("logical SQL WITH requires name AS (SELECT ...) CTEs")
  end
  let name = identifier(List.get(parts, index))?
  let following = after_cte_body(parts, index + 4, 1)?
  if following >= List.length(parts) do
    return Err("logical SQL WITH requires a final SELECT")
  end
  case String.to_lower(List.get(parts, following)) do
    "select" -> Ok(List.reverse([name] ++ reversed))
    "," -> cte_names(parts, following + 1, [name] ++ reversed)
    _ -> Err("logical SQL WITH requires a final SELECT")
  end
end

pub fn model_select(raw :: String) -> ModelSelect!String do
  if Bytes.length(Bytes.from_utf8(raw)) > 16384 do
    return Err("logical SQL model text exceeds 16 KiB")
  end
  let trimmed = String.trim(raw)
  let sql = if String.ends_with(trimmed, ";") do
    String.slice(trimmed, 0, String.length(trimmed) - 1)
  else
    trimmed
  end
  let head = Option.ok_or(Regex.captures(~r/\A(SELECT|WITH)\b/i, sql),
    "logical SQL must start with SELECT or WITH")?
  let parts = tokens(sql)?
  if List.length(parts) > 4096
    || List.any(List.tail(parts), fn part -> String.to_lower(part) == "with" end) do
    return Err("logical SQL requires one leading WITH list")
  end
  let names = if String.to_lower(List.get(head, 1)) == "with" do
    cte_names(parts, 1, [])?
  else
    []
  end
  Ok(ModelSelect { sql: sql, ctes: names })
end
