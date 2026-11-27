from FileFacts import JsFile, Syntax, Declaration, ModuleFact, Parameter, Argument, checked_syntax
from Syntax import Token, tokens, split, texts, word, scope, contains_word
from Literals import cook
from Source import slice, span

pub struct ModuleLink do
  from_path :: String
  specifier :: String
  to_path :: String
end

pub struct Modules do
  files :: Map<String, JsFile>
  links :: List<ModuleLink>
end

pub struct Value do
  file :: JsFile
  syntax :: Syntax
end

pub fn expression(file :: JsFile, items :: List<Token>, kind :: String) -> Value!String do
  if List.length(items) == 0 do
    return Err("missing expression")
  end
  let start = List.head(items).start
  let stop = List.get(items, List.length(items) - 1).stop
  let text = slice(file.source, start, stop)?
  Ok(Value {
    file: file,
    syntax: Syntax { kind: kind, text: text, span: span(file.source, start, stop) }
  })
end

pub fn value_tokens(value :: Value) -> List<Token>!String do
  checked_syntax(value.file, value.syntax)?
  tokens(value.file.source, value.syntax.span.start_byte, value.syntax.span.end_byte)
end

fn syntax_tokens(file :: JsFile, syntax :: Syntax) -> List<Token>!String do
  value_tokens(Value { file: file, syntax: syntax })
end

fn declaration_name(declaration :: Declaration, name :: String, file :: JsFile) -> Bool do
  case declaration.name do
    Some(syntax) ->
      if syntax.kind == "identifier" || syntax.kind == "type_identifier" do
        return syntax.text == name
      end
      if syntax.kind == "object_pattern" || syntax.kind == "array_pattern" do
        case syntax_tokens(file, syntax) do
          Ok(items) -> contains_word(items, name)
          Err(_) -> true
        end
      else
        false
      end
    None -> false
  end
end

pub fn parameter_shadow(file :: JsFile, name :: String, at :: Int) -> Bool do
  List.any(file.facts.declarations,
    fn declaration do
      if at < declaration.span.start_byte || at >= declaration.span.end_byte do
        return false
      end
      List.any(declaration.parameters,
        fn param do
          if param.name.kind == "identifier" do
            return param.name.text == name
          end
          case syntax_tokens(file, param.name) do
            Ok(items) -> contains_word(items, name)
            Err(_) -> true
          end
        end)
    end)
end

fn catch_shadow(items :: List<Token>, name :: String, at :: Int) -> Bool do
  case items do
    keyword :: params :: body :: rest ->
      if keyword.text == "catch"
        && params.tag == "("
        && body.tag == "{"
        && body.start <= at
        && at < body.stop
        && contains_word(params.children, name) do
        return true
      end
      if keyword.start <= at && at < keyword.stop && catch_shadow(keyword.children, name, at) do
        return true
      end
      catch_shadow([params, body] ++ rest, name, at)
    item :: rest ->
      if item.start <= at && at < item.stop && catch_shadow(item.children, name, at) do
        return true
      end
      catch_shadow(rest, name, at)
    [] -> false
  end
end

fn prefix(prefix_items :: List<Int>, items :: List<Int>) -> Bool do
  case (prefix_items, items) do
    ([], _) -> true
    (first :: more, actual :: rest) -> first == actual && prefix(more, rest)
    _ -> false
  end
end

fn no_shadow(file :: JsFile, tree :: List<Token>, name :: String, at :: Int) -> Bool do
  !parameter_shadow(file, name, at) && !catch_shadow(tree, name, at)
end

pub fn named_declarations(file :: JsFile, name :: String) -> List<(Int, Declaration)> do
  List.filter(List.enumerate(file.facts.declarations),
    fn pair -> declaration_name(Tuple.second(pair), name, file) end)
end

fn assignment(text :: String) -> Bool do
  List.contains([
      "=",
      "+=",
      "-=",
      "*=",
      "%=",
      "**=",
      "&&=",
      "||=",
      "??=",
      "&=",
      "|=",
      "^=",
      "<<=",
      ">>=",
      ">>>=",
      "++",
      "--"
    ],
    text)
end

fn direct_property_read(items :: List<Token>, previous :: String) -> Bool do
  case items do
    dot :: key :: rest ->
      let next = if List.length(rest) == 0 do
        ""
      else
        List.head(rest).text
      end
      dot.text == "."
        && word(key.text)
        && previous != "["
        && previous != "{"
        && !assignment(next)
        && next != "in"
        && next != "of"
    _ -> false
  end
end

pub fn safe_uses(items :: List<Token>,
  name :: String,
  binding_at :: Int,
  object :: Bool,
  previous :: String,
  enclosing_write :: Bool) -> Bool do
  case items do
    item :: rest ->
      let following = if List.length(rest) == 0 do
        ""
      else
        List.head(rest).text
      end
      let writes_previous = List.contains(["++", "--", "delete"], previous)
      if item.text == name && item.start != binding_at && previous != "." && previous != "?." do
        if enclosing_write
          || assignment(following)
          || writes_previous
          || (object && !direct_property_read(rest, previous)) do
          return false
        end
      end
      let group_write = enclosing_write
        || (List.length(item.children) > 0 && (assignment(following) || writes_previous))
      if !safe_uses(item.children, name, binding_at, object, item.tag, group_write) do
        return false
      end
      safe_uses(rest, name, binding_at, object, item.text, enclosing_write)
    [] -> true
  end
end

fn literal_tokens(items :: List<Token>) -> Bool do
  case items do
    [inner, op, qualifier] ->
      op.text == "as" && qualifier.text == "const" && literal_tokens([inner])
    [item] ->
      if item.tag == "(" do
        literal_tokens(item.children)
      else
        item.tag == "string" || (item.tag == "template" && List.length(item.children) == 1)
      end
    _ -> false
  end
end

fn literal_value(value :: Value) -> Bool do
  case value_tokens(value) do
    Ok(items) -> literal_tokens(items)
    Err(_) -> false
  end
end

pub struct Property do
  key :: String
  value :: Value
  explicit :: Bool
end

fn property(file :: JsFile, items :: List<Token>) -> Property!String do
  case items do
    [name] ->
      if !word(name.text) || name.text == "__proto__" do
        return Err("unsupported shorthand property")
      end
      Ok(Property {
        key: name.text,
        value: expression(file, [name], "identifier")?,
        explicit: false
      })
    key :: colon :: rest ->
      if colon.text != ":" do
        return Err("unsupported object property")
      end
      let name = if key.tag == "string" do
        cook(file.source, key.start + 1, key.stop - 1)?
      else if word(key.text) || Regex.is_match(~r/\A(?:0|[1-9][0-9]*)\z/, key.text) do
        key.text
      else
        return Err("dynamic object key")
      end
      if name == "__proto__" do
        return Err("prototype property")
      end
      Ok(Property { key: name, value: expression(file, rest, "")?, explicit: true })
    _ -> Err("unsupported object property")
  end
end

fn read_properties(file :: JsFile,
  fields :: List<List<Token>>,
  result :: List<Property>) -> List<Property>!String do
  case fields do
    [[]] -> Ok(List.reverse(result))
    [] -> Ok(List.reverse(result))
    items :: rest ->
      let entry = property(file, items)?
      if List.any(result, fn previous -> previous.key == entry.key end) do
        return Err("duplicate object key")
      end
      read_properties(file, rest, [entry] ++ result)
  end
end

fn token_properties(file :: JsFile, items :: List<Token>) -> List<Property>!String do
  case items do
    [object] ->
      if object.tag == "{" do
        return read_properties(file, split(object.children, ","), [])
      end
      if object.tag == "(" do
        return token_properties(file, object.children)
      end
      Err("expected object literal")
    [object, op, qualifier] ->
      if op.text == "as" && qualifier.text == "const" do
        token_properties(file, [object])
      else
        Err("expected literal object assertion")
      end
    _ -> Err("expected object literal")
  end
end

pub fn properties(value :: Value) -> List<Property>!String do
  token_properties(value.file, value_tokens(value)?)
end

fn known_constant(file :: JsFile, index :: Int, member :: String) -> Value!String do
  case List.find(file.facts.string_constants, fn constant -> constant.declaration == index end) do
    Some(constant) ->
      let value = Value { file: file, syntax: constant.value }
      if member == "" && literal_value(value) do
        return Ok(value)
      end
      if member != "" do
        case List.find(properties(value)?, fn entry -> entry.key == member && entry.explicit end) do
          Some(entry) ->
            if literal_value(entry.value) do
              return Ok(entry.value)
            end
          None -> ()
        end
      end
      Err("constant has no literal value")
    None -> Err("no const initializer")
  end
end

struct Alias do
  local :: String
  remote :: String
  specifier :: String
end

fn aliases(pieces :: List<List<Token>>, specifier :: String, importing :: Bool) -> List<Alias> do
  List.flat_map(pieces,
    fn tokens do
      case texts(tokens) do
        [first, middle, last] -> do
          if middle == "as" && word(first) && word(last) do
            if importing do
              [Alias { local: last, remote: first, specifier: specifier }]
            else
              [Alias { local: first, remote: last, specifier: specifier }]
            end
          else
            []
          end
        end
        [name] -> if word(name) do
          [Alias { local: name, remote: name, specifier: specifier }]
        else
          []
        end
        _ -> []
      end
    end)
end

fn module_specifier(file :: JsFile, fact :: ModuleFact) -> String!String do
  case fact.source do
    Some(source) ->
      checked_syntax(file, source)?
      if source.kind != "string" do
        return Err("expected static module specifier")
      end
      cook(file.source, source.span.start_byte + 1, source.span.end_byte - 1)
    None -> Ok("")
  end
end

fn import_list(items :: List<Token>, specifier :: String) -> List<Alias> do
  case items do
    group :: from_word :: source :: _ ->
      if group.tag == "{" && from_word.text == "from" && source.tag == "string" do
        return aliases(split(group.children, ","), specifier, true)
      end
      case texts(items) do
        "*" :: "as" :: name :: "from" :: _ ->
          if word(name) do
            [Alias { local: name, remote: "*", specifier: specifier }]
          else
            []
          end
        name :: "from" :: _ ->
          if word(name) do
            [Alias { local: name, remote: "default", specifier: specifier }]
          else
            []
          end
        name :: "," :: _ ->
          if word(name) do
            [Alias { local: name, remote: "default", specifier: specifier }]
              ++ import_list(List.tail(List.tail(items)), specifier)
          else
            []
          end
        _ -> []
      end
    _ -> []
  end
end

fn import_aliases(file :: JsFile, fact :: ModuleFact) -> List<Alias>!String do
  let specifier = module_specifier(file, fact)?
  case syntax_tokens(file, fact.syntax)? do
    first :: rest ->
      if first.text == "import" && specifier != "" do
        Ok(import_list(rest, specifier))
      else
        Ok([])
      end
    [] -> Ok([])
  end
end

fn target_file(modules :: Modules, from_path :: String, specifier :: String) -> JsFile!String do
  let targets = List.filter(modules.links,
    fn item -> item.from_path == from_path && item.specifier == specifier end)
  case targets do
    [item] ->
      if Map.has_key(modules.files, item.to_path) do
        Ok(Map.get(modules.files, item.to_path))
      else
        Err("resolved module lacks FileFacts")
      end
    _ -> Err("module target is missing or ambiguous")
  end
end

fn without_statement(tree :: List<Token>, fact :: ModuleFact) -> List<Token> do
  List.filter(tree,
    fn item -> item.start < fact.syntax.span.start_byte
      || item.stop > fact.syntax.span.end_byte end)
end

fn imported_value(modules :: Modules,
  file :: JsFile,
  tree :: List<Token>,
  local :: String,
  member :: String,
  hops :: Int) -> Value!String do
  let all = List.flat_map(file.facts.imports,
    fn fact do
      case import_aliases(file, fact) do
        Ok(names) -> List.map(names, fn alias -> (fact, alias) end)
        Err(_) -> []
      end
    end)
  case List.filter(all, fn entry -> Tuple.second(entry).local == local end) do
    [(fact, alias)] ->
      if hops >= 3 do
        return Err("import hop limit")
      end
      let target = target_file(modules, file.source.path, alias.specifier)?
      if alias.remote == "*" && member != "" do
        return exported_value(modules, target, member, "", hops + 1)
      end
      if alias.remote != "*" do
        if member != "" do
          let uses = without_statement(tree, fact)
          if !safe_uses(uses, local, -1, true, "", false) do
            return Err("imported object may change")
          end
        end
        return exported_value(modules, target, alias.remote, member, hops + 1)
      end
      Err("expected a namespace member")
    _ -> Err("no unique import")
  end
end

fn local_value(modules :: Modules,
  file :: JsFile,
  tree :: List<Token>,
  name :: String,
  member :: String,
  at :: Int,
  hops :: Int) -> Value!String do
  if file.facts.has_syntax_errors || !no_shadow(file, tree, name, at) do
    return Err("scope is uncertain")
  end
  case named_declarations(file, name) do
    [(index, declaration)] ->
      let declared_at = declaration.span.start_byte
      if declared_at >= at || !prefix(scope(tree, declared_at), scope(tree, at)) do
        return Err("constant is outside the use scope")
      end
      if !safe_uses(tree, name, declared_at, member != "", "", false) do
        return Err("binding may change")
      end
      known_constant(file, index, member)
    [] -> imported_value(modules, file, tree, name, member, hops)
    _ -> Err("ambiguous declaration")
  end
end

fn export_fact(modules :: Modules,
  file :: JsFile,
  tree :: List<Token>,
  fact :: ModuleFact,
  name :: String,
  member :: String,
  hops :: Int) -> Option<Value>!String do
  let items = syntax_tokens(file, fact.syntax)?
  case items do
    keyword :: form :: rest ->
      if keyword.text != "export" do
        return Ok(None)
      end
      if form.tag == "{" do
        let specifier = module_specifier(file, fact)?
        case List.filter(aliases(split(form.children, ","), specifier, false),
          fn alias -> alias.remote == name end) do
          [alias] ->
            if specifier == "" do
              let uses = without_statement(tree, fact)
              return Ok(Some(local_value(modules,
                file,
                uses,
                alias.local,
                member,
                file.source.size + 1,
                hops)?))
            end
            if hops >= 3 do
              return Err("re-export hop limit")
            end
            let next = target_file(modules, file.source.path, specifier)?
            return Ok(Some(exported_value(modules, next, alias.local, member, hops + 1)?))
          [] -> return Ok(None)
          _ -> return Err("ambiguous export")
        end
      end
      if form.text == "const" do
        let start = form.stop
        let stop = fact.syntax.span.end_byte
        let names = List.filter(named_declarations(file, name),
          fn pair -> Tuple.second(pair).span.start_byte >= start
            && Tuple.second(pair).span.end_byte <= stop end)
        if List.length(names) == 1 do
          return Ok(Some(local_value(modules,
            file,
            tree,
            name,
            member,
            file.source.size + 1,
            hops)?))
        end
      end
      if form.text == "default" && name == "default" && member == "" do
        let value = expression(file, List.filter(rest, fn item -> item.text != ";" end), "")?
        if literal_value(value) do
          return Ok(Some(value))
        end
        case value_tokens(value)? do
          [item] ->
            if word(item.text) do
              return Ok(Some(local_value(modules, file, tree, item.text, "", item.start, hops)?))
            end
          _ -> ()
        end
        return Err("unsupported default export")
      end
      Ok(None)
    _ -> Ok(None)
  end
end

fn find_export(modules :: Modules,
  file :: JsFile,
  tree :: List<Token>,
  facts :: List<ModuleFact>,
  name :: String,
  member :: String,
  hops :: Int,
  found :: Option<Value>) -> Option<Value>!String do
  case facts do
    fact :: rest ->
      case export_fact(modules, file, tree, fact, name, member, hops)? do
        Some(value) ->
          case found do
            Some(_) -> Err("ambiguous export")
            None -> find_export(modules, file, tree, rest, name, member, hops, Some(value))
          end
        None -> find_export(modules, file, tree, rest, name, member, hops, found)
      end
    [] -> Ok(found)
  end
end

fn star_specifiers(file :: JsFile,
  facts :: List<ModuleFact>,
  collected :: List<String>) -> List<String>!String do
  case facts do
    fact :: rest ->
      case texts(syntax_tokens(file, fact.syntax)?) do
        "export" :: "*" :: "from" :: _ ->
          star_specifiers(file, rest, [module_specifier(file, fact)?] ++ collected)
        _ -> star_specifiers(file, rest, collected)
      end
    [] -> Ok(collected)
  end
end

fn star_value(modules :: Modules,
  file :: JsFile,
  specifiers :: List<String>,
  name :: String,
  member :: String,
  hops :: Int,
  found :: Option<Value>) -> Option<Value>!String do
  case specifiers do
    specifier :: rest ->
      if hops >= 3 do
        return Err("re-export hop limit")
      end
      let target = target_file(modules, file.source.path, specifier)?
      case find_exported_value(modules, target, name, member, hops + 1)? do
        Some(value) ->
          case found do
            Some(_) -> Err("ambiguous star export")
            None -> star_value(modules, file, rest, name, member, hops, Some(value))
          end
        None -> star_value(modules, file, rest, name, member, hops, found)
      end
    [] -> Ok(found)
  end
end

fn find_exported_value(modules :: Modules,
  file :: JsFile,
  name :: String,
  member :: String,
  hops :: Int) -> Option<Value>!String do
  if file.facts.has_syntax_errors do
    return Err("export syntax is uncertain")
  end
  case file.tree do
    Some(tree) ->
      let direct = find_export(modules, file, tree, file.facts.exports, name, member, hops, None)?
      case direct do
        Some(_) -> Ok(direct)
        None ->
          if name == "default" do
            Ok(None)
          else
            star_value(modules,
              file,
              star_specifiers(file, file.facts.exports, [])?,
              name,
              member,
              hops,
              None)
          end
      end
    None -> Err("export scope is uncertain")
  end
end

fn exported_value(modules :: Modules,
  file :: JsFile,
  name :: String,
  member :: String,
  hops :: Int) -> Value!String do
  case find_exported_value(modules, file, name, member, hops)? do
    Some(value) -> Ok(value)
    None -> Err("no statically known export")
  end
end

pub fn resolve_constant(modules :: Modules,
  file :: JsFile,
  tree :: List<Token>,
  items :: List<Token>) -> Value!String do
  case items do
    [name] ->
      if word(name.text) do
        return local_value(modules, file, tree, name.text, "", name.start, 0)
      end
    [name, dot, member] ->
      if word(name.text) && dot.text == "." && word(member.text) do
        return local_value(modules, file, tree, name.text, member.text, name.start, 0)
      end
    _ -> ()
  end
  Err("not a constant reference")
end

pub struct Helper do
  body :: Value
  arguments :: Map<String, Value>
end

fn has_line_break(file :: JsFile, start :: Int, stop :: Int) -> Bool!String do
  Ok(Regex.is_match(~r/[\r\n\u{2028}\u{2029}]/, slice(file.source, start, stop)?))
end

fn continued_expression(file :: JsFile, previous :: Token, items :: List<Token>) -> Bool!String do
  case items do
    item :: rest ->
      let joins_after = List.contains(["+", "-", "*", "%", "?", ":", ".", "?.", "&&", "||", "??"],
        previous.text)
      let joins_before = List.contains([
          "+",
          "-",
          "*",
          "%",
          "?",
          ":",
          ".",
          "?.",
          "&&",
          "||",
          "??",
          "(",
          "["
        ],
        item.text)
      if !joins_after && !joins_before && has_line_break(file, previous.stop, item.start)? do
        return Ok(false)
      end
      continued_expression(file, item, rest)
    [] -> Ok(true)
  end
end

fn return_tokens(file :: JsFile, body :: Token) -> List<Token>!String do
  case body.children do
    keyword :: first :: rest ->
      if keyword.text != "return"
        || has_line_break(file, keyword.stop, first.start)?
        || !continued_expression(file,
          first,
          List.filter(rest, fn item -> item.text != ";" end))? do
        return Err("expected one return expression")
      end
      case split([first] ++ rest, ";") do
        [value] -> Ok(value)
        [value, []] -> Ok(value)
        _ -> Err("expected one return statement")
      end
    _ -> Err("expected one return statement")
  end
end

fn helper_body(file :: JsFile, declaration :: Declaration) -> Value!String do
  let items = tokens(file.source, declaration.span.start_byte, declaration.span.end_byte)?
  if declaration.kind == "arrow_function" do
    case split(items, "=>") do
      [header, body] ->
        if List.contains(texts(header), "async")
          || List.length(body) == 0
          || List.head(body).tag == "{" do
          return Err("expected synchronous expression-bodied arrow")
        end
        return expression(file, body, "")
      _ -> return Err("unsupported arrow")
    end
  end
  case items do
    first :: _ ->
      let body = List.last(items)
      if first.text == "function" && body.tag == "{" do
        return expression(file, return_tokens(file, body)?, "")
      end
    _ -> ()
  end
  Err("unsupported helper body")
end

fn bind_arguments(file :: JsFile,
  parameters :: List<Parameter>,
  args :: List<Argument>,
  bindings :: Map<String, Value>) -> Map<String, Value>!String do
  case (parameters, args) do
    ([], []) -> Ok(bindings)
    (param :: params, arg :: remaining) ->
      if param.name.kind != "identifier"
        || !word(param.name.text)
        || arg.value.kind == "spread_element" do
        return Err("unsupported helper parameter or argument")
      end
      case param.default_value do
        Some(_) -> return Err("helper has default parameter")
        None -> ()
      end
      checked_syntax(file, arg.value)?
      bind_arguments(file,
        params,
        remaining,
        Map.put(bindings, param.name.text, Value { file: file, syntax: arg.value }))
    _ -> Err("helper parameter count differs")
  end
end

fn preceding_const(items :: List<Token>, at :: Int, previous :: String) -> Bool do
  case items do
    item :: rest ->
      if item.start == at do
        return previous == "const"
      end
      if item.start < at && at < item.stop do
        return preceding_const(item.children, at, "")
      end
      preceding_const(rest, at, item.text)
    [] -> false
  end
end

fn pick_helper(file :: JsFile,
  tree :: List<Token>,
  name :: String,
  at :: Int) -> Declaration!String do
  if file.facts.has_syntax_errors || !no_shadow(file, tree, name, at) do
    return Err("helper scope is uncertain")
  end
  let matches = List.map(named_declarations(file, name),
    fn candidate -> Tuple.second(candidate) end)
  let functions = List.filter(matches,
    fn declaration -> declaration.kind == "function_declaration"
      || declaration.kind == "arrow_function" end)
  case functions do
    [declaration] ->
      let name_at = case declaration.name do
        Some(syntax) -> syntax.span.start_byte
        None -> declaration.span.start_byte
      end
      if !prefix(scope(tree, name_at), scope(tree, at))
        || !safe_uses(tree, name, name_at, false, "", false) do
        return Err("helper binding may change")
      end
      if declaration.kind == "function_declaration" && List.length(matches) == 1 do
        return Ok(declaration)
      end
      if declaration.kind == "arrow_function"
        && List.length(matches) == 2
        && declaration.span.start_byte < at
        && preceding_const(tree, name_at, "")
        && List.any(matches,
          fn binding do
            case binding.initializer do
              Some(init) -> binding.kind == "variable_declarator"
                && init.span.start_byte == declaration.span.start_byte
                && init.span.end_byte == declaration.span.end_byte
              None -> false
            end
          end) do
        return Ok(declaration)
      end
      Err("helper is not a direct stable binding")
    _ -> Err("no unique local helper")
  end
end

pub fn resolve_helper(value :: Value, tree :: List<Token>) -> Helper!String do
  let file = value.file
  case List.find(file.facts.calls,
    fn candidate -> candidate.kind == "call"
      && candidate.span.start_byte == value.syntax.span.start_byte
      && candidate.span.end_byte == value.syntax.span.end_byte end) do
    Some(candidate) ->
      checked_syntax(file, candidate.callee)?
      if candidate.callee.kind != "identifier" || !word(candidate.callee.text) do
        return Err("helper callee is not a direct identifier")
      end
      let declaration = pick_helper(file, tree, candidate.callee.text, candidate.span.start_byte)?
      let args = bind_arguments(file, declaration.parameters, candidate.arguments, Map.new())?
      Ok(Helper { body: helper_body(file, declaration)?, arguments: args })
    None -> Err("no call fact for helper")
  end
end
