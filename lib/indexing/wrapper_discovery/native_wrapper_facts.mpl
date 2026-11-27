from FileFacts import Syntax
from Source import Span
from WrapperFacts import FactRef, IndexLocation

pub struct ParsedParameter do
  syntax :: Syntax
  name :: Syntax
  label :: Option<Syntax>
  default_value :: Option<Syntax>
end deriving(Json)

pub struct ParsedDeclaration do
  kind :: String
  name :: Option<Syntax>
  span :: Span
  enclosing_declaration :: Option<Int>
  parameters :: List<ParsedParameter>
end deriving(Json)

pub struct ParsedArgument do
  label :: Option<Syntax>
  value :: Syntax
end deriving(Json)

pub struct ParsedInvocation do
  kind :: String
  callee :: Syntax
  span :: Span
  enclosing_declaration :: Option<Int>
  arguments :: List<ParsedArgument>
end deriving(Json)

pub struct ParsedWrapperFacts do
  language :: String
  extractor_version :: Int
  has_syntax_errors :: Bool
  declarations :: List<ParsedDeclaration>
  calls :: List<ParsedInvocation>
end deriving(Json)

pub fn read_wrapper_facts(bytes :: Bytes) -> ParsedWrapperFacts!String do
  if Bytes.length(bytes) > 4194304 do
    return Err("FileFacts exceeds extractor bounds")
  end
  let facts = ParsedWrapperFacts.from_json(Bytes.to_utf8(bytes)?)?
  if (facts.language == "swift" && facts.extractor_version == 2)
    || (List.contains(["ts", "tsx", "js", "jsx"], facts.language) && facts.extractor_version == 1) do
    Ok(facts)
  else
    Err("unsupported FileFacts for wrapper discovery")
  end
end

pub fn fact_ref(path :: String, ordinal :: Int) -> FactRef do
  FactRef { path: path, ordinal: ordinal }
end

pub fn fact_location(path :: String, span :: Span) -> IndexLocation do
  IndexLocation {
    path: path,
    start_byte: span.start_byte,
    end_byte: span.end_byte,
    line: span.line,
    column: span.column,
    end_line: span.end_line,
    end_column: span.end_column
  }
end
