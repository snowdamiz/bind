use tree_sitter::Node;

use crate::facts::{
    child, children, semantic, string_like, Argument, CallKind, Extractor, Parameter,
};
use crate::ScanResult;

pub(crate) fn visit(extractor: &mut Extractor<'_>, node: Node<'_>) -> ScanResult<Option<usize>> {
    match node.kind() {
        "function_declaration"
        | "function_expression"
        | "generator_function_declaration"
        | "generator_function"
        | "arrow_function"
        | "method_definition"
        | "function_signature"
        | "method_signature"
        | "abstract_method_signature" => {
            let mut parameters = Vec::new();
            if let Some(list) = node.child_by_field_name("parameters") {
                for parameter in children(list).filter(semantic) {
                    extractor.deadline.check()?;
                    parameters.push(parameter_fact(extractor, parameter)?);
                }
            } else if let Some(parameter) = node.child_by_field_name("parameter").filter(semantic) {
                parameters.push(parameter_fact(extractor, parameter)?);
            }
            let name = node
                .child_by_field_name("name")
                .or_else(|| inferred_name(node));
            return extractor
                .declaration(node, name, parameters, None)
                .map(Some);
        }
        "class_declaration"
        | "abstract_class_declaration"
        | "class"
        | "interface_declaration"
        | "internal_module"
        | "enum_declaration" => {
            return extractor
                .declaration(node, node.child_by_field_name("name"), Vec::new(), None)
                .map(Some);
        }
        "variable_declarator"
        | "public_field_definition"
        | "field_definition"
        | "type_alias_declaration" => {
            let name = node
                .child_by_field_name("name")
                .or_else(|| node.child_by_field_name("property"));
            let value = node.child_by_field_name("value").filter(semantic);
            let id = extractor.declaration(node, name, Vec::new(), value)?;
            if let Some(value) = value {
                let is_const = node
                    .parent()
                    .and_then(|parent| parent.child_by_field_name("kind"))
                    .is_some_and(|kind| kind.kind() == "const");
                if is_const && string_like(value, extractor.deadline)? {
                    extractor.string_constant(id, value)?;
                }
            }
        }
        "import_statement" | "import_alias" => {
            let module = node.child_by_field_name("source").or_else(|| {
                child(node, "import_require_clause")
                    .and_then(|clause| clause.child_by_field_name("source"))
            });
            extractor.module_fact(false, node, module)?;
        }
        "export_statement" => {
            extractor.module_fact(true, node, node.child_by_field_name("source"))?
        }
        "assignment_expression" => {
            if let Some(left) = node.child_by_field_name("left") {
                if is_commonjs_export(extractor, left)? {
                    extractor.module_fact(true, node, None)?;
                }
            }
        }
        "call_expression" | "new_expression" => call(extractor, node)?,
        _ => {}
    }
    Ok(None)
}

fn inferred_name(node: Node<'_>) -> Option<Node<'_>> {
    let parent = node.parent()?;
    if parent.child_by_field_name("value") != Some(node) {
        return None;
    }
    match parent.kind() {
        "variable_declarator" | "public_field_definition" => parent.child_by_field_name("name"),
        "field_definition" => parent.child_by_field_name("property"),
        "pair" => parent.child_by_field_name("key"),
        _ => None,
    }
}

fn parameter_fact<'a>(extractor: &Extractor<'a>, node: Node<'_>) -> ScanResult<Parameter<'a>> {
    let (name, default) = match node.kind() {
        "assignment_pattern" => (
            node.child_by_field_name("left"),
            node.child_by_field_name("right"),
        ),
        "required_parameter" | "optional_parameter" => (
            node.child_by_field_name("pattern")
                .or_else(|| node.child_by_field_name("name")),
            node.child_by_field_name("value"),
        ),
        _ => (Some(node), None),
    };
    Ok(Parameter {
        syntax: extractor.syntax(node)?,
        name: extractor.syntax(name.unwrap_or(node))?,
        label: None,
        default_value: extractor.optional_syntax(default)?,
    })
}

fn is_commonjs_export(extractor: &Extractor<'_>, left: Node<'_>) -> ScanResult<bool> {
    let Some(object) = left.child_by_field_name("object") else {
        return Ok(false);
    };
    Ok(extractor.text(object)? == "exports"
        || is_module_exports(extractor, object)?
        || is_module_exports(extractor, left)?)
}

fn is_module_exports(extractor: &Extractor<'_>, node: Node<'_>) -> ScanResult<bool> {
    let Some(object) = node.child_by_field_name("object") else {
        return Ok(false);
    };
    if extractor.text(object)? != "module" {
        return Ok(false);
    }
    if let Some(property) = node.child_by_field_name("property") {
        return Ok(extractor.text(property)? == "exports");
    }
    if let Some(index) = node.child_by_field_name("index") {
        return Ok(matches!(
            extractor.text(index)?,
            "\"exports\"" | "'exports'"
        ));
    }
    Ok(false)
}

fn call(extractor: &mut Extractor<'_>, node: Node<'_>) -> ScanResult<()> {
    let (kind, callee) = if node.kind() == "new_expression" {
        (
            CallKind::Constructor,
            node.child_by_field_name("constructor"),
        )
    } else {
        (CallKind::Call, node.child_by_field_name("function"))
    };
    let Some(callee) = callee.filter(semantic) else {
        return Ok(());
    };
    let mut kind = kind;
    let mut args = Vec::new();
    let mut has_string = false;
    let mut first_arg = None;
    if let Some(list) = node.child_by_field_name("arguments").filter(semantic) {
        if list.kind() == "template_string" {
            kind = CallKind::TaggedTemplate;
            has_string = true;
            args.push(Argument {
                label: None,
                value: extractor.syntax(list)?,
            });
        } else {
            for arg in children(list).filter(semantic) {
                extractor.deadline.check()?;
                first_arg.get_or_insert(arg);
                if !has_string {
                    has_string = string_like(arg, extractor.deadline)?;
                }
                args.push(Argument {
                    label: None,
                    value: extractor.syntax(arg)?,
                });
            }
        }
    }
    if callee.kind() == "import"
        || (callee.kind() == "identifier" && extractor.text(callee)? == "require")
    {
        extractor.module_fact(false, node, first_arg)?;
    }
    extractor.call(node, kind, callee, args, has_string)
}
