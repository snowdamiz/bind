from LogicalSql.Model import ModelSelect

pub struct Ast do
  kind :: String
  value :: String
  alias_name :: String
  children :: List<Ast>
end

# The 26.3.72.6 dump uses one space per level and omits zero child counts.
fn read_node(lines :: List<String>, index :: Int, depth :: Int) -> (Ast, Int)!String do
  if index >= List.length(lines) || depth > 64 do
    return Err("invalid ClickHouse AST extent")
  end
  let (without_count, count) = case Regex.captures(
    ~r/\A(.*) \(children ([1-9][0-9]{0,3})\)\z/, List.get(lines, index)) do
    Some(parts) -> (List.get(parts, 1), Option.unwrap_or(String.to_int(List.get(parts, 2)), 0))
    None -> (List.get(lines, index), 0)
  end
  let (label, alias_name) = case Regex.captures(
    ~r/\A(.*) \(alias ([A-Za-z0-9_]+)\)\z/, without_count) do
    Some(parts) -> (List.get(parts, 1), List.get(parts, 2))
    None -> (without_count, "")
  end
  let parts = Option.ok_or(Regex.captures(
    ~r/\A( *)([A-Za-z][A-Za-z0-9]*)(?: ([^\x00-\x1f\x7f]+))?\z/,
    label), "invalid ClickHouse AST line")?
  if String.length(List.get(parts, 1)) != depth do
    return Err("invalid ClickHouse AST indentation")
  end
  let (children, next) = read_children(lines, index + 1, depth + 1, count, [])?
  Ok((Ast {
    kind: List.get(parts, 2), value: List.get(parts, 3), alias_name: alias_name,
    children: children
  }, next))
end

fn read_children(lines :: List<String>, index :: Int, depth :: Int,
  count :: Int, reversed :: List<Ast>) -> (List<Ast>, Int)!String do
  if count == 0 do
    return Ok((List.reverse(reversed), index))
  end
  let (child, next) = read_node(lines, index, depth)?
  read_children(lines, next, depth, count - 1, [child] ++ reversed)
end

pub fn parse_ast(body :: String) -> Ast!String do
  if !String.ends_with(body, "\n") do
    return Err("incomplete ClickHouse AST response")
  end
  let lines = String.split(String.slice(body, 0, String.length(body) - 1), "\n")
  if List.length(lines) > 4096 do
    return Err("ClickHouse AST exceeds 4096 nodes")
  end
  let (root, next) = read_node(lines, 0, 0)?
  if next != List.length(lines) do
    return Err("unexpected trailing ClickHouse AST nodes")
  end
  Ok(root)
end

fn is_kind(node :: Ast, kind :: String) -> Bool do
  node.kind == kind && node.value == ""
end

# A UNION has one expression list. Output modifiers add children at the root.
fn branches(node :: Ast) -> List<Ast>!String do
  case node.children do
    [list] when is_kind(node, "SelectWithUnionQuery") && is_kind(list, "ExpressionList") ->
      if List.length(list.children) == 0 || !List.all(list.children, fn arm -> is_kind(arm, "SelectQuery") end) do
        Err("logical SQL requires SELECT branches")
      else
        Ok(list.children)
      end
    _ -> Err("logical SQL requires one SELECT without FORMAT or INTO OUTFILE")
  end
end

fn allows_function(name :: String) -> Bool do
  List.contains([
    "count", "COUNT", "countIf", "sum", "SUM", "sumIf", "sumDistinct", "avg", "AVG", "avgIf",
    "min", "MIN", "minIf", "max", "MAX", "maxIf", "any", "anyLast", "argMin", "argMax",
    "uniq", "uniqExact", "uniqCombined", "uniqCombined64", "uniqIf", "groupArray",
    "groupUniqArray", "quantile", "quantiles", "quantileExact", "quantileTDigest",
    "quantilesTDigest", "median", "stddevPop", "stddevSamp", "varPop", "varSamp",
    "corr", "covarPop", "covarSamp", "topK",
    "now", "now64", "today", "yesterday", "toDate", "toDate32", "toDateTime",
    "toDateTime64", "toUnixTimestamp", "toUnixTimestamp64Milli", "fromUnixTimestamp64Milli",
    "toStartOfMinute", "toStartOfHour", "toStartOfDay", "toStartOfWeek", "toStartOfMonth",
    "toStartOfQuarter", "toStartOfYear", "toStartOfInterval", "toMonday", "toYear",
    "toMonth", "toDayOfMonth", "toDayOfWeek", "toHour", "toMinute", "dateDiff",
    "dateAdd", "dateSub", "formatDateTime", "toTimeZone", "toIntervalSecond",
    "toIntervalMinute", "toIntervalHour", "toIntervalDay", "toIntervalWeek",
    "toIntervalMonth", "toIntervalQuarter", "toIntervalYear",
    "equals", "notEquals", "less", "lessOrEquals", "greater", "greaterOrEquals",
    "and", "or", "not", "in", "notIn", "globalIn", "globalNotIn", "exists",
    "if", "multiIf", "coalesce", "ifNull", "nullIf", "isNull", "isNotNull", "assumeNotNull",
    "plus", "minus", "multiply", "divide", "intDiv", "modulo", "negate", "abs", "sign",
    "round", "floor", "ceil", "trunc", "exp", "log", "log2", "log10", "sqrt", "pow",
    "least", "greatest", "isFinite", "isNaN", "toInt32", "toInt64", "toUInt32",
    "toUInt64", "toFloat64", "toInt64OrNull", "toFloat64OrNull", "toString", "CAST",
    "lower", "upper", "lowerUTF8", "upperUTF8", "length", "lengthUTF8", "empty", "notEmpty",
    "substring", "substringUTF8", "concat", "startsWith", "endsWith", "position",
    "positionCaseInsensitive", "like", "notLike", "ilike", "notILike", "match",
    "replaceAll", "splitByChar", "splitByString", "trimBoth",
    "tuple", "tupleElement", "array", "arrayElement", "arrayJoin", "arrayMap",
    "arrayFilter", "arraySort", "arrayDistinct", "arrayConcat", "arraySlice",
    "arrayMin", "arrayMax", "arraySum", "arrayFlatten", "arrayStringConcat", "has",
    "hasAny", "hasAll", "lambda", "row_number", "rank", "dense_rank", "lagInFrame", "leadInFrame"
  ], name)
end

fn table_reference(node :: Ast, ctes :: Set<String>, views :: Set<String>) -> List<String>!String do
  if List.length(node.children) != 0 || !Regex.is_match(~r/\A[A-Za-z0-9_]+\z/, node.value) do
    return Err("logical SQL requires unqualified table references")
  end
  if Set.contains(ctes, node.value) do
    return Ok([])
  end
  if Set.contains(views, node.value) do
    return Ok([node.value])
  end
  Err("logical SQL table is outside the authorized views and CTE scope")
end

fn check_set_arguments(node :: Ast) -> Unit!String do
  case node.children do
    [arguments] when is_kind(arguments, "ExpressionList") ->
      case arguments.children do
        [_, right] when right.kind == "Literal" || right.kind == "Subquery"
          || (right.kind == "Function" && List.contains(["tuple", "array"], right.value)) -> Ok(())
        _ -> Err("logical SQL IN requires values or a checked subquery")
      end
    _ -> Err("invalid logical SQL IN")
  end
end

fn check_exists_arguments(node :: Ast) -> Unit!String do
  case node.children do
    [arguments] when is_kind(arguments, "ExpressionList") ->
      case arguments.children do
        [query] when query.kind == "Subquery" -> Ok(())
        _ -> Err("logical SQL EXISTS requires a checked subquery")
      end
    _ -> Err("invalid logical SQL EXISTS")
  end
end

fn check_children(children :: List<Ast>, ctes :: Set<String>,
  views :: Set<String>) -> List<String>!String do
  let references = for child in children do
    check_node(child, ctes, views)?
  end
  Ok(List.flatten(references))
end

fn check_node(node :: Ast, ctes :: Set<String>, views :: Set<String>) -> List<String>!String do
  case node.kind do
    "TableExpression" ->
      case node.children do
        [source] when node.value == "" && source.kind == "TableIdentifier" -> table_reference(source, ctes, views)
        [source] when node.value == "" && source.kind == "Subquery" -> check_node(source, ctes, views)
        _ -> Err("logical SQL forbids table functions and table modifiers")
      end
    "Function" ->
      if !allows_function(node.value) do
        return Err("logical SQL function is outside the allowlist")
      end
      if List.contains(["in", "notIn", "globalIn", "globalNotIn"], node.value) do
        check_set_arguments(node)?
      end
      if node.value == "exists" do
        check_exists_arguments(node)?
      end
      check_children(node.children, ctes, views)
    "SelectWithUnionQuery" -> check_children(branches(node)?, ctes, views)
    "SelectQuery" ->
      if node.value != "" do
        return Err("invalid logical SQL select query")
      end
      check_children(node.children, ctes, views)
    "Subquery" ->
      case node.children do
        [query] when node.value == "" && query.kind == "SelectWithUnionQuery" -> check_node(query, ctes, views)
        _ -> Err("invalid logical SQL subquery")
      end
    "Identifier" ->
      if List.length(node.children) != 0 || !Regex.is_match(~r/\A[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)*\z/, node.value) do
        return Err("invalid logical SQL identifier")
      end
      Ok([])
    "Literal" ->
      if List.length(node.children) != 0 || node.value == "" do
        return Err("invalid logical SQL literal")
      end
      Ok([])
    kind ->
      # WindowListElement is excluded because 26.3.72.6 omits its window definition children.
      if node.value != "" || !List.contains([
        "ExpressionList", "TablesInSelectQuery", "TablesInSelectQueryElement", "TableJoin",
        "ArrayJoin", "OrderByElement", "Asterisk", "QualifiedAsterisk", "WindowDefinition"
      ], kind) do
        return Err("logical SQL contains an unsupported AST node")
      end
      check_children(node.children, ctes, views)
  end
end

fn check_definitions(definitions :: List<Ast>, names :: List<String>, ctes :: Set<String>,
  views :: Set<String>) -> List<String>!String do
  case (definitions, names) do
    ([], []) -> Ok([])
    _ ->
      if List.length(definitions) == 0 || List.length(names) == 0 do
        return Err("logical SQL WITH list differs from its AST")
      end
      let entry = List.head(definitions)
      let name = List.head(names)
      let refs = case entry.children do
        [body] when is_kind(entry, "WithElement") && body.kind == "Subquery" ->
          check_node(body, ctes, views)?
        _ -> return Err("invalid logical SQL CTE declaration")
      end
      let rest = check_definitions(List.tail(definitions), List.tail(names), Set.add(ctes, name), views)?
      Ok(refs ++ rest)
  end
end

pub fn referenced_views(ast :: Ast, model :: ModelSelect, views :: Set<String>) -> Set<String>!String do
  let arms = branches(ast)?
  let ctes = Set.from_list(model.ctes)
  if Set.size(ctes) != List.length(model.ctes)
    || List.any(model.ctes, fn name -> Set.contains(views, name) end) do
    return Err("logical SQL CTE duplicates or shadows an authorized view")
  end
  let first = List.head(arms)
  if List.length(model.ctes) == 0 do
    return Ok(Set.from_list(check_children(arms, ctes, views)?))
  end
  let with_list = leading_with(first)?
  let definitions = check_definitions(with_list.children, model.ctes, Set.new(), views)?
  let first_refs = check_children(List.tail(first.children), ctes, views)?
  let later_refs = for arm in List.tail(arms) do
    check_children(without_propagated_with(arm, with_list)?, ctes, views)?
  end
  Ok(Set.from_list(definitions ++ first_refs ++ List.flatten(later_refs)))
end

fn leading_with(select :: Ast) -> Ast!String do
  case List.take(select.children, 1) do
    [list] when is_kind(list, "ExpressionList") -> Ok(list)
    _ -> Err("logical SQL requires a leading WITH expression list")
  end
end

fn same_tree(left :: Ast, right :: Ast) -> Bool do
  left.kind == right.kind && left.value == right.value && left.alias_name == right.alias_name
    && same_children(left.children, right.children)
end

fn same_children(left :: List<Ast>, right :: List<Ast>) -> Bool do
  if List.length(left) != List.length(right) do
    return false
  end
  List.all(List.zip(left, right), fn((a, b)) -> same_tree(a, b) end)
end

# The pinned parser appends a clone of the leading WITH list to later UNION arms.
fn without_propagated_with(arm :: Ast, original :: Ast) -> List<Ast>!String do
  let count = List.length(arm.children)
  if count == 0 || !same_tree(List.last(arm.children), original) do
    return Err("logical SQL UNION has an unexpected propagated WITH list")
  end
  Ok(List.take(arm.children, count - 1))
end

# A generated CTE must contribute exactly the expected qualified physical table.
fn physical_sources(node :: Ast) -> List<String>!String do
  if node.kind == "SelectWithUnionQuery" do
    let _ = branches(node)?
  end
  if node.kind == "Function" && !allows_function(node.value)
    && !List.contains(["_CAST", "unhex", "mapContains", "fromUnixTimestamp64Nano"], node.value) do
    return Err("invalid logical SQL prelude function")
  end
  if node.kind == "TableExpression" do
    case node.children do
      [source] when source.kind == "TableIdentifier" && List.length(source.children) == 0 ->
        return Ok([source.value])
      [source] when source.kind == "Subquery" -> ()
      _ -> return Err("invalid logical SQL prelude source")
    end
  end
  if List.contains(["Set", "TableIdentifier", "WithElement", "QueryParameter"], node.kind) do
    return Err("invalid logical SQL prelude node")
  end
  let sources = for child in node.children do
    physical_sources(child)?
  end
  Ok(List.flatten(sources))
end

pub fn check_assembled(assembled :: Ast, admitted :: Ast, expected_tables :: List<String>,
  has_model_ctes :: Bool) -> Unit!String do
  let count = List.length(expected_tables)
  let restored = if count == 0 do
    assembled
  else
    let arms = branches(assembled)?
    let first = List.head(arms)
    let with_list = leading_with(first)?
    if List.length(with_list.children) < count do
      return Err("logical SQL prelude is missing from assembled AST")
    end
    for (entry, expected) in List.zip(List.take(with_list.children, count), expected_tables) do
      case entry.children do
        [body] when is_kind(entry, "WithElement") && is_kind(body, "Subquery") ->
          case body.children do
            [query] ->
              let _ = branches(query)?
              if physical_sources(query)? != [expected] do
                return Err("logical SQL prelude source differs from the scoped relation")
              end
            _ -> return Err("invalid logical SQL prelude subquery")
          end
        _ -> return Err("invalid logical SQL prelude declaration")
      end
    end
    let model_entries = List.drop(with_list.children, count)
    let model_with = %{with_list | children: model_entries}
    let model_children = if has_model_ctes do
      [model_with] ++ List.tail(first.children)
    else
      if List.length(model_entries) != 0 do
        return Err("unexpected logical SQL prelude declaration")
      end
      List.tail(first.children)
    end
    let later_arms = for arm in List.tail(arms) do
      let children = without_propagated_with(arm, with_list)?
      let restored = if has_model_ctes do children ++ [model_with] else children end
      %{arm | children: restored}
    end
    let list = List.head(assembled.children)
    %{assembled | children: [%{list | children: [%{first | children: model_children}] ++ later_arms}]}
  end
  if !same_tree(restored, admitted) do
    return Err("assembled logical SQL AST differs from the admitted model AST")
  end
  Ok(())
end
