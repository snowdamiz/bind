use serde::Serialize;
use tree_sitter::Node;

use crate::facts::{
    child, children, semantic, string_like, Argument, CallKind, Extractor, Parameter, Span, Syntax,
};
use crate::ScanResult;

#[derive(Serialize)]
#[serde(tag = "shape", rename_all = "snake_case")]
pub(crate) enum Expression<'a> {
    String {
        interpolations: Vec<Interpolation<'a>>,
    },
    Dictionary {
        entries: Vec<DictionaryEntry<'a>>,
    },
}

#[derive(Serialize)]
pub(crate) struct Interpolation<'a> {
    span: Span,
    arguments: Vec<Argument<'a>>,
}

#[derive(Serialize)]
pub(crate) struct DictionaryEntry<'a> {
    key: Syntax<'a>,
    value: Syntax<'a>,
}

pub(crate) fn string_syntax<'a>(
    extractor: &Extractor<'a>,
    node: Node<'_>,
) -> ScanResult<Syntax<'a>> {
    let mut syntax = extractor.syntax(node)?;
    if !node.has_error() {
        let interpolations = match node.kind() {
            "line_string_literal" | "multi_line_string_literal" => interpolations(extractor, node)?,
            "raw_string_literal" => {
                let mut result = Vec::new();
                for part in children(node) {
                    extractor.deadline.check()?;
                    if part.kind() == "raw_str_interpolation" {
                        result.extend(interpolations(extractor, part)?);
                    }
                }
                result
            }
            _ => return Ok(syntax),
        };
        syntax.swift = Some(Expression::String { interpolations });
    }
    Ok(syntax)
}

fn interpolations<'a>(
    extractor: &Extractor<'a>,
    node: Node<'_>,
) -> ScanResult<Vec<Interpolation<'a>>> {
    let mut result = Vec::new();
    let mut start = None;
    let mut arguments = Vec::new();
    for part in children(node) {
        extractor.deadline.check()?;
        match part.kind() {
            "\\(" | "raw_str_interpolation_start" => start = Some(part),
            "interpolated_expression" => {
                if let Some(value) = part.child_by_field_name("value").filter(semantic) {
                    arguments.push(Argument {
                        label: extractor.optional_syntax(part.child_by_field_name("name"))?,
                        value: extractor.syntax(value)?,
                    });
                }
            }
            ")" => {
                if let Some(first) = start.take() {
                    result.push(Interpolation {
                        span: Span::covering(first, part),
                        arguments: std::mem::take(&mut arguments),
                    });
                }
            }
            _ => {}
        }
    }
    Ok(result)
}

fn argument_syntax<'a>(
    extractor: &Extractor<'a>,
    node: Node<'_>,
    label: Option<Node<'_>>,
) -> ScanResult<Syntax<'a>> {
    let mut syntax = string_syntax(extractor, node)?;
    if node.kind() != "dictionary_literal"
        || node.has_error()
        || !label.is_some_and(|name| extractor.text(name) == Ok("metadata"))
    {
        return Ok(syntax);
    }
    let mut entries = Vec::new();
    let mut keys = node.walk();
    let mut values = node.walk();
    for (key, value) in node
        .children_by_field_name("key", &mut keys)
        .zip(node.children_by_field_name("value", &mut values))
    {
        extractor.deadline.check()?;
        entries.push(DictionaryEntry {
            key: string_syntax(extractor, key)?,
            value: extractor.syntax(value)?,
        });
    }
    syntax.swift = Some(Expression::Dictionary { entries });
    Ok(syntax)
}

pub(crate) fn visit(extractor: &mut Extractor<'_>, node: Node<'_>) -> ScanResult<Option<usize>> {
    match node.kind() {
        "import_declaration" => {
            let module = child(node, "identifier");
            extractor.module_fact(false, node, module)?;
            if let Some(modifiers) = child(node, "modifiers") {
                if children(modifiers).filter(semantic).any(|part| {
                    part.kind() == "attribute"
                        && child(part, "user_type")
                            .is_some_and(|name| extractor.text(name) == Ok("_exported"))
                }) {
                    extractor.module_fact(true, node, module)?;
                }
            }
        }
        "class_declaration" | "protocol_declaration" => {
            return extractor
                .declaration(node, node.child_by_field_name("name"), Vec::new(), None)
                .map(Some);
        }
        "function_declaration"
        | "protocol_function_declaration"
        | "init_declaration"
        | "deinit_declaration"
        | "subscript_declaration"
        | "lambda_literal" => {
            return callable(extractor, node).map(Some);
        }
        "property_declaration" | "enum_entry" => bindings(extractor, node)?,
        "typealias_declaration" | "protocol_property_declaration" => {
            extractor.declaration(
                node,
                node.child_by_field_name("name"),
                Vec::new(),
                node.child_by_field_name("value"),
            )?;
        }
        "call_expression" | "constructor_expression" | "macro_invocation" => call(extractor, node)?,
        _ => {}
    }
    Ok(None)
}

fn callable(extractor: &mut Extractor<'_>, node: Node<'_>) -> ScanResult<usize> {
    let name = match node.kind() {
        "init_declaration" => child(node, "init"),
        "deinit_declaration" => child(node, "deinit"),
        "subscript_declaration" => child(node, "subscript"),
        "lambda_literal" => None,
        _ => node.child_by_field_name("name"),
    };
    let mut parameters = Vec::new();
    let mut cursor = node.walk();
    if node.kind() == "lambda_literal" {
        if let Some(list) = node
            .child_by_field_name("type")
            .and_then(|ty| child(ty, "lambda_function_type_parameters"))
        {
            for parameter in children(list).filter(semantic) {
                extractor.deadline.check()?;
                parameters.push(parameter_fact(extractor, parameter)?);
            }
        }
    } else if cursor.goto_first_child() {
        loop {
            extractor.deadline.check()?;
            let part = cursor.node();
            if part.kind() == "parameter" && !part.is_missing() {
                parameters.push(parameter_fact(extractor, part)?);
            } else if cursor.field_name() == Some("default_value") {
                if let Some(parameter) = parameters.last_mut() {
                    parameter.default_value = extractor.optional_syntax(Some(part))?;
                }
            }
            if !cursor.goto_next_sibling() {
                break;
            }
        }
    }
    extractor.declaration(node, name, parameters, None)
}

fn parameter_fact<'a>(extractor: &Extractor<'a>, node: Node<'_>) -> ScanResult<Parameter<'a>> {
    let name = node.child_by_field_name("name").unwrap_or(node);
    Ok(Parameter {
        syntax: extractor.syntax(node)?,
        name: extractor.syntax(name)?,
        label: extractor.optional_syntax(node.child_by_field_name("external_name"))?,
        default_value: None,
    })
}

fn bindings(extractor: &mut Extractor<'_>, node: Node<'_>) -> ScanResult<()> {
    let is_constant = node.kind() == "enum_entry"
        || child(node, "value_binding_pattern").is_some_and(|kind| child(kind, "let").is_some());
    let mut cursor = node.walk();
    if !cursor.goto_first_child() {
        return Ok(());
    }
    let mut name = None;
    let mut value = None;
    loop {
        extractor.deadline.check()?;
        let part = cursor.node();
        match cursor.field_name() {
            Some("name") => {
                if let Some(name) = name {
                    binding(extractor, node, name, value.take(), is_constant)?;
                }
                name = Some(part);
            }
            Some("value" | "raw_value") => {
                value = Some(part);
            }
            _ => {}
        }
        if !cursor.goto_next_sibling() {
            if let Some(name) = name {
                binding(extractor, node, name, value, is_constant)?;
            }
            return Ok(());
        }
    }
}

fn binding(
    extractor: &mut Extractor<'_>,
    node: Node<'_>,
    name: Node<'_>,
    value: Option<Node<'_>>,
    is_constant: bool,
) -> ScanResult<()> {
    let id = extractor.declaration(node, Some(name), Vec::new(), value)?;
    if let Some(value) = value.filter(semantic) {
        if is_constant && string_like(value, extractor.deadline)? {
            extractor.string_constant(id, value)?;
        }
    }
    Ok(())
}

fn call(extractor: &mut Extractor<'_>, node: Node<'_>) -> ScanResult<()> {
    let (kind, callee, suffix) = match node.kind() {
        "macro_invocation" => (
            CallKind::Macro,
            child(node, "simple_identifier"),
            child(node, "call_suffix"),
        ),
        "constructor_expression" => (
            CallKind::Constructor,
            node.child_by_field_name("constructed_type"),
            child(node, "constructor_suffix"),
        ),
        _ => (
            CallKind::Call,
            children(node).find(semantic),
            child(node, "call_suffix"),
        ),
    };
    let (Some(callee), Some(suffix)) = (callee.filter(semantic), suffix) else {
        return Ok(());
    };
    let mut arguments = Vec::new();
    let mut has_string = false;
    if let Some(list) = child(suffix, "value_arguments") {
        // Swift uses the same grammar node for bracket subscripts.
        if child(list, "[").is_some() {
            return Ok(());
        }
        for arg in children(list).filter(|arg| arg.kind() == "value_argument") {
            extractor.deadline.check()?;
            if let Some(value) = arg.child_by_field_name("value").filter(semantic) {
                if !has_string {
                    has_string = string_like(value, extractor.deadline)?;
                }
                let label = arg.child_by_field_name("name");
                arguments.push(Argument {
                    label: extractor.optional_syntax(label)?,
                    value: argument_syntax(extractor, value, label)?,
                });
            }
        }
    }
    let mut label = None;
    for part in children(suffix).filter(semantic) {
        extractor.deadline.check()?;
        match part.kind() {
            "simple_identifier" => label = Some(part),
            "lambda_literal" => arguments.push(Argument {
                label: extractor.optional_syntax(label.take())?,
                value: extractor.syntax(part)?,
            }),
            _ => {}
        }
    }
    extractor.call(node, kind, callee, arguments, has_string)
}
