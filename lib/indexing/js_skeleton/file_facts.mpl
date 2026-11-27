from Source import Source, Span, new_source, slice, span
from Syntax import Token, tokens, contains_word

pub struct Syntax do
  kind :: String
  text :: String
  span :: Span
end deriving(Json)

pub struct Parameter do
  name :: Syntax
  default_value :: Option<Syntax>
end deriving(Json)

pub struct Declaration do
  kind :: String
  name :: Option<Syntax>
  span :: Span
  parameters :: List<Parameter>
  initializer :: Option<Syntax>
end deriving(Json)

pub struct ModuleFact do
  syntax :: Syntax
  source :: Option<Syntax>
end deriving(Json)

pub struct Constant do
  declaration :: Int
  value :: Syntax
end deriving(Json)

pub struct Argument do
  value :: Syntax
end deriving(Json)

pub struct Call do
  kind :: String
  callee :: Syntax
  span :: Span
  arguments :: List<Argument>
end deriving(Json)

pub struct FileFacts do
  extractor_version :: Int
  language :: String
  has_syntax_errors :: Bool
  declarations :: List<Declaration>
  imports :: List<ModuleFact>
  exports :: List<ModuleFact>
  string_constants :: List<Constant>
  calls :: List<Call>
end deriving(Json)

pub struct JsFile do
  source :: Source
  facts :: FileFacts
  tree :: Option<List<Token>>
end

pub fn read_file(path :: String, source :: Bytes, facts :: Bytes) -> JsFile!String do
  if Bytes.length(source) > 524288 || Bytes.length(facts) > 4194304 do
    return Err("source or FileFacts exceeds extractor bounds")
  end
  let _ = Bytes.to_utf8(source)?
  let decoded = FileFacts.from_json(Bytes.to_utf8(facts)?)?
  if decoded.extractor_version != 1
    || !List.contains(["js", "jsx", "ts", "tsx"], decoded.language) do
    return Err("expected JavaScript or TypeScript FileFacts v1")
  end
  let input = new_source(path, source)
  let tree = if decoded.has_syntax_errors do
    None
  else
    case tokens(input, 0, input.size) do
      Ok(items) ->
        if contains_word(items, "eval") || contains_word(items, "with") do
          None
        else
          Some(items)
        end
      Err(_) -> None
    end
  end
  Ok(JsFile { source: input, facts: decoded, tree: tree })
end

pub fn checked_syntax(file :: JsFile, syntax :: Syntax) -> Unit!String do
  let text = slice(file.source, syntax.span.start_byte, syntax.span.end_byte)?
  let computed = span(file.source, syntax.span.start_byte, syntax.span.end_byte)
  if text != syntax.text
    || computed.line != syntax.span.line
    || computed.column != syntax.span.column
    || computed.end_line != syntax.span.end_line
    || computed.end_column != syntax.span.end_column do
    Err("FileFacts syntax does not match source")
  else
    Ok(())
  end
end
