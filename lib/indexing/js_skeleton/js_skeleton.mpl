from Source import Source, SourceRef, source_ref, slice, byte, new_source
from FileFacts import JsFile, Syntax, read_file, checked_syntax
from Resolution import (
  ModuleLink,
  Modules,
  Value,
  expression,
  value_tokens,
  properties,
  resolve_constant,
  resolve_helper,
  parameter_shadow,
  named_declarations,
  safe_uses
)
from Syntax import Token, texts, word
from Literals import cook

pub type Style do
  Message
  Console
  Pino
  Winston
  WinstonSplat
end

pub type Segment do
  Lit(String)
  HoleIndex(Int)
end deriving(Json)

pub struct Hole do
  n :: Int
  expr :: String
  source :: SourceRef
  substituted :: List<SourceRef>
  origin :: String
  type_hint :: Option<String>
  class_hint :: Option<String>
end deriving(Json)

pub struct PayloadKey do
  key :: String
  expr :: String
  source :: SourceRef
end deriving(Json)

pub struct Variant do
  condition :: SourceRef
  condition_expr :: String
  substituted :: List<SourceRef>
  branch :: SourceRef
  consequent :: Bool
end deriving(Json)

pub struct LiteralSource do
  segment :: Int
  sources :: List<SourceRef>
end deriving(Json)

pub struct Skeleton do
  kind :: String
  callsite :: SourceRef
  skeleton :: List<Segment>
  holes :: List<Hole>
  literal_sources :: List<LiteralSource>
  payload_keys :: List<PayloadKey>
  completeness :: String
  variant_of :: Option<SourceRef>
  branches :: List<Variant>
end deriving(Json)

type Piece do
  PieceText(String, List<SourceRef>)
  Gap(Hole)
end

struct Draft do
  pieces :: List<Piece>
  branches :: List<Variant>
end

struct Context do
  modules :: Modules
  tree :: Option<List<Token>>
  arguments :: Map<String, Value>
  in_helper :: Bool
end

fn reference(value :: Value) -> SourceRef do
  SourceRef { path: value.file.source.path, text: value.syntax.text, span: value.syntax.span }
end

fn literal(text :: String) -> Draft do
  Draft { pieces: [PieceText(text, [])], branches: [] }
end

fn simple_hole(value :: Value,
  origin :: String,
  type_hint :: Option<String>,
  class_hint :: Option<String>) -> Hole do
  Hole {
    n: 0,
    expr: value.syntax.text,
    source: reference(value),
    substituted: [],
    origin: origin,
    type_hint: type_hint,
    class_hint: class_hint
  }
end

fn opaque(value :: Value) -> Draft do
  Draft { pieces: [Gap(simple_hole(value, "opaque", None, None))], branches: [] }
end

fn merge(left :: Draft, right :: Draft) -> Draft do
  Draft { pieces: left.pieces ++ right.pieces, branches: left.branches ++ right.branches }
end

fn product(left :: List<Draft>, right :: List<Draft>) -> List<Draft>!String do
  if List.length(left) * List.length(right) > 4 do
    return Err("conditional variant limit")
  end
  Ok(List.flat_map(left, fn a -> List.map(right, fn b -> merge(a, b) end) end))
end

fn draft(piece :: Piece) -> Draft do
  Draft { pieces: [piece], branches: [] }
end

fn has_shape(value :: Draft) -> Bool do
  List.any(value.pieces,
    fn piece do
      case piece do
        PieceText(_, _) -> true
        Gap(_) -> false
      end
    end)
end

fn is_opaque_gap(value :: Draft) -> Bool do
  case value.pieces do
    [Gap(hole)] -> hole.origin == "opaque"
    _ -> false
  end
end

fn duplicated_or_dynamic(context :: Context, value :: Value, items :: List<Token>) -> Bool do
  case items do
    first :: _ ->
      if !word(first.text) do
        return false
      end
      if parameter_shadow(value.file, first.text, first.start) do
        return true
      end
      case context.tree do
        Some(tree) ->
          case named_declarations(value.file, first.text) do
            [(_, declaration)] -> !safe_uses(tree,
              first.text,
              declaration.span.start_byte,
              false,
              "",
              false)
            [] -> !safe_uses(tree, first.text, -1, false, "", false)
            _ -> true
          end
        None -> false
      end
    [] -> false
  end
end

fn call_expression(value :: Value) -> Bool do
  value.syntax.kind == "call_expression"
    || List.any(value.file.facts.calls,
      fn candidate -> candidate.span.start_byte == value.syntax.span.start_byte
        && candidate.span.end_byte == value.syntax.span.end_byte end)
end

fn inspect_output(items :: List<Token>) -> Bool do
  case items do
    [first, dot, member, args] ->
      first.text == "util" && dot.text == "." && member.text == "inspect" && args.tag == "("
    _ -> false
  end
end

fn dynamic_origin(context :: Context,
  value :: Value,
  items :: List<Token>,
  origin :: String) -> String do
  let parts = texts(items)
  if call_expression(value)
    || List.contains(parts, "[")
    || List.contains(parts, "message")
    || List.contains(parts, "stack")
    || parts == ["error"]
    || parts == ["err"]
    || duplicated_or_dynamic(context, value, items) do
    "opaque"
  else
    origin
  end
end

struct Replacement do
  start :: Int
  stop :: Int
  argument :: SourceRef
  text :: String
end

fn stable_base(items :: List<Token>) -> Bool do
  case items do
    [item] -> word(item.text) || item.tag == "("
    _ -> false
  end
end

fn replacements(context :: Context,
  items :: List<Token>,
  previous :: String) -> List<Replacement>!String do
  case items do
    item :: rest ->
      if List.contains(["=>", "function", "class", "{"], item.text) || item.tag == "template" do
        return Err("unsupported parameter reference scope")
      end
      let nested = replacements(context, item.children, "")?
      let tail = replacements(context, rest, item.text)?
      if previous != "." && previous != "?." && Map.has_key(context.arguments, item.text) do
        let argument = Map.get(context.arguments, item.text)
        let source = reference(argument)
        let text = if stable_base(value_tokens(argument)?) do
          source.text
        else
          "(" <> source.text <> ")"
        end
        return Ok([Replacement { start: item.start, stop: item.stop, argument: source, text: text }]
          ++ nested
          ++ tail)
      end
      Ok(nested ++ tail)
    [] -> Ok([])
  end
end

fn substitute(value :: Value,
  at :: Int,
  replacements :: List<Replacement>,
  parts :: List<String>) -> String!String do
  case replacements do
    item :: rest ->
      let prefix = slice(value.file.source, at, item.start)?
      substitute(value, item.stop, rest, [item.text, prefix] ++ parts)
    [] ->
      let suffix = slice(value.file.source, at, value.syntax.span.end_byte)?
      Ok(String.join(List.reverse([suffix] ++ parts), ""))
  end
end

fn inlined_hole(context :: Context,
  value :: Value,
  items :: List<Token>,
  class_hint :: Option<String>) -> Hole!String do
  case items do
    [item] ->
      if Map.has_key(context.arguments, item.text) do
        let argument = Map.get(context.arguments, item.text)
        let arg_tokens = value_tokens(argument)?
        let caller = Context {
          modules: context.modules,
          tree: context.tree,
          arguments: Map.new(),
          in_helper: false
        }
        return Ok(simple_hole(argument,
          dynamic_origin(caller, argument, arg_tokens, "inlined"),
          None,
          class_hint))
      end
    _ -> ()
  end
  let edits = replacements(context, items, "")?
  if List.length(edits) == 0 do
    return Ok(simple_hole(value, "opaque", None, class_hint))
  end
  let origin = if call_expression(value) || List.contains(texts(items), "message") do
    "opaque"
  else
    "inlined"
  end
  Ok(Hole {
    n: 0,
    expr: substitute(value, value.syntax.span.start_byte, edits, [])?,
    source: reference(value),
    substituted: List.map(edits, fn edit -> edit.argument end),
    origin: origin,
    type_hint: None,
    class_hint: class_hint
  })
end

fn gap(context :: Context, value :: Value, items :: List<Token>, origin :: String) -> Hole!String do
  let class_hint = if inspect_output(items)
    || List.contains(["object", "array"], value.syntax.kind) do
    Some("until")
  else
    None
  end
  if context.in_helper do
    return inlined_hole(context, value, items, class_hint)
  end
  Ok(simple_hole(value, dynamic_origin(context, value, items, origin), None, class_hint))
end

fn leaf(context :: Context,
  value :: Value,
  items :: List<Token>,
  origin :: String) -> Draft!String do
  Ok(draft(Gap(gap(context, value, items, origin)?)))
end

fn template_pieces(context :: Context,
  file :: JsFile,
  parts :: List<Token>,
  output :: List<Piece>) -> List<Piece>!String do
  case parts do
    part :: rest ->
      if part.tag == "fragment" do
        let text = cook(file.source, part.start, part.stop)?
        let source = source_ref(file.source, part.start, part.stop)?
        return template_pieces(context, file, rest, [PieceText(text, [source])] ++ output)
      end
      let value = expression(file, part.children, "")?
      let hole = gap(context, value, part.children, "interpolation")?
      template_pieces(context, file, rest, [Gap(hole)] ++ output)
    [] -> Ok(List.reverse(output))
  end
end

fn from_template(context :: Context, value :: Value, item :: Token) -> Draft!String do
  Ok(Draft { pieces: template_pieces(context, value.file, item.children, [])?, branches: [] })
end

fn conditional_parts(items :: List<Token>,
  depth :: Int,
  left :: List<Token>) -> (List<Token>, List<Token>)!String do
  case items do
    item :: rest ->
      if item.text == ":" && depth == 0 do
        return Ok((List.reverse(left), rest))
      end
      let next = if item.text == "?" do
        depth + 1
      else if item.text == ":" do
        depth - 1
      else
        depth
      end
      conditional_parts(rest, next, [item] ++ left)
    [] -> Err("missing conditional separator")
  end
end

fn take_question(items :: List<Token>,
  condition :: List<Token>) -> (List<Token>, List<Token>)!String do
  case items do
    item :: rest ->
      if item.text == "?" do
        return Ok((List.reverse(condition), rest))
      end
      take_question(rest, [item] ++ condition)
    [] -> Err("expected conditional question")
  end
end

fn mark_branch(drafts :: List<Draft>, branch :: Variant) -> List<Draft> do
  List.map(drafts,
    fn item -> Draft { pieces: item.pieces, branches: [branch] ++ item.branches } end)
end

fn conditional(context :: Context,
  value :: Value,
  items :: List<Token>,
  depth :: Int) -> List<Draft>!String do
  let (condition_items, clauses) = take_question(items, [])?
  let (first, second) = conditional_parts(clauses, 0, [])?
  let condition = expression(value.file, condition_items, "")?
  let yes = expression(value.file, first, "")?
  let no = expression(value.file, second, "")?
  let first_branch = build(context, yes, first, "opaque", depth + 1)?
  let second_branch = build(context, no, second, "opaque", depth + 1)?
  if List.length(first_branch) + List.length(second_branch) > 4 do
    return Err("conditional variant limit")
  end
  let origin = reference(condition)
  let (condition_expr, substituted) = if context.in_helper do
    let hole = inlined_hole(context, condition, condition_items, None)?
    let sources = if hole.source.span.start_byte != origin.span.start_byte
      || hole.source.span.end_byte != origin.span.end_byte do
      [hole.source]
    else
      hole.substituted
    end
    (hole.expr, sources)
  else
    (origin.text, [])
  end
  let left = Variant {
    condition: origin,
    condition_expr: condition_expr,
    substituted: substituted,
    branch: reference(yes),
    consequent: true
  }
  let right = Variant {
    condition: origin,
    condition_expr: condition_expr,
    substituted: substituted,
    branch: reference(no),
    consequent: false
  }
  Ok(mark_branch(first_branch, left) ++ mark_branch(second_branch, right))
end

# A plus in an exponent or in a unary operand does not start a new term.
fn plus_terms(items :: List<Token>,
  previous :: String,
  start :: List<Token>,
  parts :: List<List<Token>>) -> List<List<Token>> do
  case items do
    item :: rest ->
      if item.text == "+"
        && List.length(start) > 0
        && !List.contains(["+", "-", "*", "%", "**", "~", "!", "=", "<", ">"], previous) do
        let last = List.head(start)
        let exponent = Regex.is_match(~r/\A[0-9][0-9_.]*[eE]\z/, last.text)
          && last.stop == item.start
        if !exponent do
          return plus_terms(rest, "+", [], [List.reverse(start)] ++ parts)
        end
      end
      plus_terms(rest, item.text, [item] ++ start, parts)
    [] -> List.reverse([List.reverse(start)] ++ parts)
  end
end

fn concat_terms(context :: Context,
  value :: Value,
  terms :: List<List<Token>>,
  depth :: Int,
  output :: List<Draft>) -> List<Draft>!String do
  case terms do
    items :: rest ->
      let operand = expression(value.file, items, "")?
      let parts = build(context, operand, items, "concat", depth + 1)?
      concat_terms(context, value, rest, depth, product(output, parts)?)
    [] -> Ok(output)
  end
end

fn build(context :: Context,
  value :: Value,
  items :: List<Token>,
  origin :: String,
  depth :: Int) -> List<Draft>!String do
  if depth > 64 do
    return Err("expression nesting exceeds limit")
  end
  case items do
    [inner, op, qualifier] ->
      if op.text == "as"
        && qualifier.text == "const"
        && List.contains(["", "as_expression"], value.syntax.kind) do
        return build(context, expression(value.file, [inner], "")?, [inner], origin, depth + 1)
      end
    [item] ->
      if item.tag == "string" do
        let pos = source_ref(value.file.source, item.start, item.stop)?
        return Ok([
          draft(PieceText(cook(value.file.source, item.start + 1, item.stop - 1)?, [pos]))
        ])
      end
      if item.tag == "template" do
        return Ok([from_template(context, value, item)?])
      end
      if item.tag == "(" do
        let inner = expression(value.file, item.children, "")?
        return build(context, inner, item.children, origin, depth + 1)
      end
    _ -> ()
  end
  let parts = texts(items)
  if List.any(parts,
    fn part -> List.contains([
        ",",
        ";",
        "=",
        "=>",
        "+=",
        "-=",
        "&&=",
        "||=",
        "??=",
        "yield",
        "typeof",
        "void",
        "delete"
      ],
      part) end) do
    return Ok([leaf(context, value, items, "opaque")?])
  end
  if List.contains(parts, "?") do
    if value.syntax.kind == "" || value.syntax.kind == "ternary_expression" do
      return conditional(context, value, items, depth)
    end
  end
  if List.contains(parts, "+")
    && (value.syntax.kind == "" || value.syntax.kind == "binary_expression")
    && !List.any(parts,
      fn part -> List.contains([
          "-",
          "&&",
          "||",
          "??",
          "==",
          "===",
          "!=",
          "!==",
          "<",
          ">",
          "<=",
          ">=",
          "in",
          "instanceof",
          "&",
          "|",
          "^",
          "<<",
          ">>",
          ">>>",
          "as",
          "satisfies"
        ],
        part) end) do
    let terms = plus_terms(items, "", [], [])
    if List.length(terms) > 1 do
      let joined = concat_terms(context, value, terms, depth, [Draft { pieces: [], branches: [] }])?
      if List.all(joined, has_shape) do
        return Ok(joined)
      end
    end
  end
  case context.tree do
    Some(tree) ->
      if !context.in_helper do
        case resolve_constant(context.modules, value.file, tree, items) do
          Ok(constant) -> return build(context,
            constant,
            value_tokens(constant)?,
            origin,
            depth + 1)
          Err(_) -> ()
        end
        if call_expression(value) do
          case inline_helper(context, value, tree, depth) do
            Ok(drafts) -> return Ok(drafts)
            Err(_) -> ()
          end
        end
      end
    None -> ()
  end
  Ok([leaf(context, value, items, origin)?])
end

fn inline_helper(context :: Context,
  value :: Value,
  tree :: List<Token>,
  depth :: Int) -> List<Draft>!String do
  let helper = resolve_helper(value, tree)?
  let inside = Context {
    modules: context.modules,
    tree: context.tree,
    arguments: helper.arguments,
    in_helper: true
  }
  let drafts = build(inside, helper.body, value_tokens(helper.body)?, "opaque", depth + 1)?
  if List.all(drafts, has_shape) do
    Ok(drafts)
  else
    Err("helper result is not a string-building expression")
  end
end

fn argument_value(file :: JsFile, arg :: Syntax) -> Value do
  Value { file: file, syntax: arg }
end

fn formatted_gap(context :: Context, value :: Value, code :: String) -> Hole do
  let number = if List.contains(["d", "i", "f"], code) do
    Some("number")
  else
    None
  end
  let class_hint = case code do
    "j" -> Some("json")
    "o" | "O" -> Some("until")
    _ -> None
  end
  let origin = case value_tokens(value) do
    Ok(items) -> dynamic_origin(context, value, items, "format_arg")
    Err(_) -> "opaque"
  end
  simple_hole(value, origin, number, class_hint)
end

struct Format do
  pieces :: List<Piece>
  remaining :: List<Value>
  active :: Bool
end

fn specifiers(style :: Style) -> List<Int> do
  case style do
    Pino -> [115, 100, 106, 111, 79]
    _ -> [115, 100, 105, 102, 106, 111, 79]
  end
end

fn format_at(context :: Context,
  source :: Source,
  style :: Style,
  start :: Int,
  at :: Int,
  remaining :: List<Value>,
  output :: List<Piece>,
  active :: Bool,
  provenance :: List<SourceRef>) -> Format!String do
  if at + 1 >= source.size do
    let tail = slice(source, start, source.size)?
    return Ok(Format {
      pieces: List.reverse([PieceText(tail, provenance)] ++ output),
      remaining: remaining,
      active: active
    })
  end
  if byte(source, at) != 37 do
    return format_at(context, source, style, start, at + 1, remaining, output, active, provenance)
  end
  let code = byte(source, at + 1)
  if code == 37 do
    let prefix = slice(source, start, at)?
    return format_at(context,
      source,
      style,
      at + 2,
      at + 2,
      remaining,
      [PieceText(prefix <> "%", provenance)] ++ output,
      true,
      provenance)
  end
  case remaining do
    arg :: rest ->
      if code == 99 && List.contains([Style.Console, Style.WinstonSplat], style) do
        return Err("unsupported format specifier")
      end
      if List.contains(specifiers(style), code) do
        let prefix = slice(source, start, at)?
        let specifier = slice(source, at + 1, at + 2)?
        let hole = formatted_gap(context, arg, specifier)
        return format_at(context,
          source,
          style,
          at + 2,
          at + 2,
          rest,
          [Gap(hole), PieceText(prefix, provenance)] ++ output,
          true,
          provenance)
      end
    [] -> ()
  end
  format_at(context, source, style, start, at + 1, remaining, output, active, provenance)
end

fn static_text(pieces :: List<Piece>, result :: List<String>) -> Option<String> do
  case pieces do
    PieceText(text, _) :: rest -> static_text(rest, [text] ++ result)
    Gap(_) :: _ -> None
    [] -> Some(String.join(List.reverse(result), ""))
  end
end

fn text_sources(piece :: Piece) -> List<SourceRef> do
  case piece do
    PieceText(_, sources) -> sources
    Gap(_) -> []
  end
end

fn build_value(context :: Context, value :: Value, origin :: String) -> List<Draft>!String do
  case value_tokens(value) do
    Ok(items) -> build(context, value, items, origin, 0)
    Err(_) -> Ok([opaque(value)])
  end
end

fn join_args(context :: Context,
  drafts :: List<Draft>,
  args :: List<Value>,
  force_holes :: Bool) -> List<Draft>!String do
  case args do
    value :: rest ->
      let parts = if force_holes do
        case value_tokens(value) do
          Ok(items) -> [leaf(context, value, items, "format_arg")?]
          Err(_) -> [opaque(value)]
        end
      else
        build_value(context, value, "format_arg")?
      end
      let separated = List.map(parts, fn part -> merge(literal(" "), part) end)
      join_args(context, product(drafts, separated)?, rest, force_holes)
    [] -> Ok(drafts)
  end
end

fn format_message(context :: Context,
  initial :: Draft,
  args :: List<Value>,
  style :: Style) -> List<Draft>!String do
  if List.length(args) == 0 do
    return Ok([initial])
  end
  case static_text(initial.pieces, []) do
    Some(text) ->
      let format = format_at(context,
        new_source("", Bytes.from_utf8(text)),
        style,
        0,
        0,
        args,
        [],
        false,
        List.flat_map(initial.pieces, text_sources))?
      if format.active do
        return join_args(context,
          [Draft { pieces: format.pieces, branches: initial.branches }],
          format.remaining,
          true)
      end
    None ->
      return Err("runtime format may consume additional arguments")
  end
  if style == Style.Pino || style == Style.WinstonSplat do
    Ok([initial])
  else
    join_args(context, [initial], args, false)
  end
end

struct Layout do
  message :: Value
  extras :: List<Value>
  payload :: Option<Value>
end

fn object_argument(value :: Value) -> Bool do
  if value.syntax.kind == "object" do
    return true
  end
  case value_tokens(value) do
    Ok(object :: _) -> object.tag == "{"
    _ -> false
  end
end

fn layout(args :: List<Value>, style :: Style) -> Layout!String do
  case args do
    first :: rest ->
      if style == Style.Pino && object_argument(first) do
        case rest do
          second :: extras -> return Ok(Layout {
            message: second,
            extras: extras,
            payload: Some(first)
          })
          [] -> ()
        end
      end
      if style == Style.Winston || style == Style.WinstonSplat do
        case rest do
          second :: extras ->
            if object_argument(second) do
              return Ok(Layout { message: first, extras: extras, payload: Some(second) })
            end
          [] -> ()
        end
      end
      Ok(Layout { message: first, extras: rest, payload: None })
    [] -> Err("selected call has no message argument")
  end
end

fn payload_fields(payload :: Option<Value>) -> (List<PayloadKey>, Bool) do
  case payload do
    Some(value) ->
      case properties(value) do
        Ok(fields) ->
          let keys = List.map(fields,
            fn field -> PayloadKey {
              key: field.key,
              expr: field.value.syntax.text,
              source: reference(field.value)
            } end)
          (keys, true)
        Err(_) -> ([], false)
      end
    None -> ([], true)
  end
end

fn compact(pieces :: List<Piece>,
  literals :: List<String>,
  sources :: List<List<SourceRef>>,
  output :: List<Piece>) -> List<Piece> do
  case pieces do
    PieceText(text, provenance) :: rest ->
      if text == "" do
        return compact(rest, literals, sources, output)
      end
      compact(rest, [text] ++ literals, [provenance] ++ sources, output)
    Gap(hole) :: rest ->
      if List.length(literals) == 0 do
        return compact(rest, [], [], [Gap(hole)] ++ output)
      end
      let text = PieceText(String.join(List.reverse(literals), ""),
        List.flatten(List.reverse(sources)))
      compact(rest, [], [], [Gap(hole), text] ++ output)
    [] ->
      if List.length(literals) == 0 do
        return List.reverse(output)
      end
      List.reverse([
        PieceText(String.join(List.reverse(literals), ""), List.flatten(List.reverse(sources)))
      ]
        ++ output)
  end
end

fn segment_lists(pieces :: List<Piece>,
  index :: Int,
  n :: Int,
  segments :: List<Segment>,
  holes :: List<Hole>,
  literals :: List<LiteralSource>) -> (List<Segment>, List<Hole>, List<LiteralSource>) do
  case pieces do
    PieceText(value, sources) :: rest ->
      let origin = LiteralSource { segment: index, sources: sources }
      segment_lists(rest, index + 1, n, [Lit(value)] ++ segments, holes, [origin] ++ literals)
    Gap(hole) :: rest ->
      let class_hint = if hole.class_hint == Some("until")
        && !List.any(rest, fn piece -> has_shape(draft(piece)) end) do
        Some("rest")
      else
        hole.class_hint
      end
      let numbered = Hole {
        n: n,
        expr: hole.expr,
        source: hole.source,
        substituted: hole.substituted,
        origin: hole.origin,
        type_hint: hole.type_hint,
        class_hint: class_hint
      }
      segment_lists(rest,
        index + 1,
        n + 1,
        [HoleIndex(n)] ++ segments,
        [numbered] ++ holes,
        literals)
    [] -> (List.reverse(segments), List.reverse(holes), List.reverse(literals))
  end
end

fn finish(site :: SourceRef,
  initial :: Draft,
  payload :: Option<Value>,
  keys :: List<PayloadKey>,
  known_keys :: Bool) -> Skeleton do
  let compacted = compact(initial.pieces, [], [], [])
  let pieces = if List.length(compacted) == 0 do
    [PieceText("", List.flat_map(initial.pieces, text_sources))]
  else
    compacted
  end
  let (segments, holes, literals) = segment_lists(pieces, 0, 0, [], [], [])
  let completeness = if List.length(segments) == 1
    && is_opaque_gap(Draft { pieces: pieces, branches: [] }) do
    "opaque"
  else if !known_keys || List.any(holes, fn hole -> hole.origin == "opaque" end) do
    "partial"
  else
    "full"
  end
  let kind = case payload do
    Some(_) -> "object"
    None -> "text"
  end
  let variant = if List.length(initial.branches) > 0 do
    Some(site)
  else
    None
  end
  Skeleton {
    kind: kind,
    callsite: site,
    skeleton: segments,
    holes: holes,
    literal_sources: literals,
    payload_keys: keys,
    completeness: completeness,
    variant_of: variant,
    branches: initial.branches
  }
end

fn render(context :: Context, args :: Layout, style :: Style) -> List<Draft>!String do
  let initial = build_value(context, args.message, "opaque")?
  if !List.contains([Style.Console, Style.Pino, Style.WinstonSplat], style) do
    return Ok(initial)
  end
  if List.any(args.extras, fn extra -> extra.syntax.kind == "spread_element" end) do
    return Err("spread makes argument positions uncertain")
  end
  if style == Style.Console
    && List.contains([
        "object",
        "array",
        "number",
        "true",
        "false",
        "null",
        "function_expression",
        "arrow_function",
        "class"
      ],
      args.message.syntax.kind) do
    return join_args(context, initial, args.extras, false)
  end
  let formatted = List.reduce(initial,
    Ok([]),
    fn result, item do
      let prefix = result?
      let drafts = format_message(context, item, args.extras, style)?
      Ok(prefix ++ drafts)
    end)?
  if List.length(formatted) > 4 do
    Err("conditional variant limit")
  else
    Ok(formatted)
  end
end

pub fn decode_file(path :: String, source :: Bytes, facts :: Bytes) -> JsFile!String do
  read_file(path, source, facts)
end

pub fn module_link(from_path :: String, specifier :: String, to_path :: String) -> ModuleLink do
  ModuleLink { from_path: from_path, specifier: specifier, to_path: to_path }
end

pub fn reconstruct(file :: JsFile,
  call_index :: Int,
  style :: Style,
  files :: List<JsFile>,
  links :: List<ModuleLink>) -> List<Skeleton>!String do
  if call_index < 0 || call_index >= List.length(file.facts.calls) do
    return Err("FileFacts call index outside bounds")
  end
  let selected = List.get(file.facts.calls, call_index)
  checked_syntax(file, selected.callee)?
  let site = source_ref(file.source, selected.span.start_byte, selected.span.end_byte)?
  if site.span.line != selected.span.line
    || site.span.column != selected.span.column
    || site.span.end_line != selected.span.end_line
    || site.span.end_column != selected.span.end_column do
    return Err("FileFacts call span does not match source")
  end
  let args = List.reduce(selected.arguments,
    Ok([]),
    fn result, arg do
      let values = result?
      checked_syntax(file, arg.value)?
      Ok([argument_value(file, arg.value)] ++ values)
    end)?
  let args = List.reverse(args)
  let args = layout(args, style)?
  let (keys, known_keys) = payload_fields(args.payload)
  let files = List.reduce(files,
    Map.new(),
    fn known, sibling -> Map.put(known, sibling.source.path, sibling) end)
  let modules = Modules { files: Map.put(files, file.source.path, file), links: links }
  let context = Context {
    modules: modules,
    tree: file.tree,
    arguments: Map.new(),
    in_helper: false
  }
  let drafts = case render(context, args, style) do
    Ok(found) -> found
    Err(_) -> [opaque(args.message)]
  end
  Ok(List.map(drafts, fn item -> finish(site, item, args.payload, keys, known_keys) end))
end
