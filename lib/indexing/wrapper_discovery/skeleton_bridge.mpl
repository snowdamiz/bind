from FileFacts import JsFile, FileFacts, Call, Syntax, checked_syntax
from Resolution import ModuleLink, Value, properties
from Source import SourceRef
from JsSkeleton import Skeleton, Segment, Style, reconstruct
from SwiftFacts import SourceSpan
from SwiftSkeleton import SwiftMessageSkeleton, SwiftSegment
from WrapperFacts import (
  IndexLocation, IndexExpression, MessageHole, MessagePart, WrapperMessage, PayloadField
)

pub struct ParameterUse do
  parameter :: Int
  location :: IndexLocation
end deriving(Eq, Debug)

pub fn js_expression(source :: SourceRef) -> IndexExpression do
  let span = source.span
  IndexExpression {
    text: source.text,
    location: IndexLocation {
      path: source.path,
      start_byte: span.start_byte,
      end_byte: span.end_byte,
      line: span.line,
      column: span.column,
      end_line: span.end_line,
      end_column: span.end_column
    }
  }
end

pub fn swift_expression(text :: String, span :: SourceSpan) -> IndexExpression do
  IndexExpression {
    text: text,
    location: IndexLocation {
      path: span.file,
      start_byte: span.start_byte,
      end_byte: span.end_byte,
      line: span.line,
      column: span.column,
      end_line: span.end_line,
      end_column: span.end_column
    }
  }
end

fn bind_read(hole :: MessageHole, uses :: List<ParameterUse>) -> MessagePart do
  case List.filter(uses, fn use -> use.location == hole.expression.location end) do
    [use] -> ParameterRead(use.parameter, hole)
    _ -> ReadHole(hole)
  end
end

pub fn js_message(skeleton :: Skeleton, expression :: IndexExpression,
  uses :: List<ParameterUse>) -> WrapperMessage do
  let parts = for segment in skeleton.skeleton do
    case segment do
      Segment.Lit(text) -> Literal(text)
      Segment.HoleIndex(index) ->
        let hole = List.get(skeleton.holes, index)
        bind_read(MessageHole {
          expression: js_expression(hole.source),
          origin: hole.origin,
          type_hint: hole.type_hint,
          class_hint: hole.class_hint,
          privacy: None,
          may_mask: false
        }, uses)
    end
  end
  WrapperMessage { expression: expression, parts: parts }
end

pub fn swift_message(skeleton :: SwiftMessageSkeleton, uses :: List<ParameterUse>) -> WrapperMessage do
  let parts = for segment in skeleton.segments do
    case segment do
      SwiftSegment.Lit(text) -> Literal(text)
      SwiftSegment.HoleRef(index) ->
        let hole = List.get(skeleton.holes, index)
        bind_read(MessageHole {
          expression: swift_expression(hole.expr, hole.span),
          origin: hole.origin,
          type_hint: hole.type_hint,
          class_hint: hole.class_hint,
          privacy: hole.privacy,
          may_mask: hole.may_mask
        }, uses)
    end
  end
  WrapperMessage {
    expression: swift_expression(skeleton.message_expr, skeleton.message_span),
    parts: parts
  }
end

pub fn js_payload(skeleton :: Skeleton) -> List<PayloadField> do
  for key in skeleton.payload_keys do
    PayloadField { key: key.key, expression: js_expression(key.source), type_hint: None }
  end
end

pub fn swift_payload(skeleton :: SwiftMessageSkeleton) -> List<PayloadField> do
  for key in skeleton.payload_keys do
    PayloadField {
      key: key.key,
      expression: swift_expression(key.expr, key.span),
      type_hint: key.type_hint
    }
  end
end

pub fn js_argument_messages(file :: JsFile, index :: Int, argument :: Int, files :: List<JsFile>,
  links :: List<ModuleLink>, uses :: List<ParameterUse>) -> List<WrapperMessage>!String do
  if index < 0 || index >= List.length(file.facts.calls) do
    return Err("JS site is absent")
  end
  let selected = List.get(file.facts.calls, index)
  if argument < 0 || argument >= List.length(selected.arguments) do
    return Err("JS message argument is absent")
  end
  let read = List.get(selected.arguments, argument)
  checked_syntax(file, read.value)?
  let span = read.value.span
  let expression = js_expression(SourceRef {
    path: file.source.path, text: read.value.text, span: span
  })
  let facts = file.facts
  let narrowed = JsFile {
    source: file.source,
    tree: file.tree,
    facts: FileFacts {
      extractor_version: facts.extractor_version,
      language: facts.language,
      has_syntax_errors: facts.has_syntax_errors,
      declarations: facts.declarations,
      imports: facts.imports,
      exports: facts.exports,
      string_constants: facts.string_constants,
      calls: [Call {
        kind: selected.kind,
        callee: selected.callee,
        span: selected.span,
        arguments: [read]
      }]
    }
  }
  let variants = reconstruct(narrowed, 0, Style.Message, files, links)?
  Ok(List.map(variants, fn message -> js_message(message, expression, uses) end))
end

pub fn js_argument_payload(file :: JsFile, argument :: Syntax) -> List<PayloadField>!String do
  let fields = properties(Value { file: file, syntax: argument })?
  Ok(for field in fields do
    PayloadField {
      key: field.key,
      expression: js_expression(SourceRef {
        path: field.value.file.source.path, text: field.value.syntax.text, span: field.value.syntax.span
      }),
      type_hint: None
    }
  end)
end
