use serde::Serialize;
use tree_sitter::Node;

use crate::{Deadline, Language, ScanResult, MAX_TREE_DEPTH, MAX_TREE_NODES};

#[derive(Serialize)]
pub(crate) struct FileFacts<'a> {
    extractor_version: u32,
    language: &'static str,
    has_syntax_errors: bool,
    declarations: Vec<Declaration<'a>>,
    imports: Vec<ModuleFact<'a>>,
    exports: Vec<ModuleFact<'a>>,
    string_constants: Vec<StringConstant<'a>>,
    calls: Vec<Call<'a>>,
}

#[derive(Serialize)]
struct Declaration<'a> {
    kind: &'static str,
    name: Option<Syntax<'a>>,
    span: Span,
    enclosing_declaration: Option<usize>,
    parameters: Vec<Parameter<'a>>,
    initializer: Option<Syntax<'a>>,
}

#[derive(Serialize)]
pub(crate) struct Parameter<'a> {
    pub syntax: Syntax<'a>,
    pub name: Syntax<'a>,
    pub label: Option<Syntax<'a>>,
    pub default_value: Option<Syntax<'a>>,
}

#[derive(Serialize)]
struct ModuleFact<'a> {
    syntax: Syntax<'a>,
    source: Option<Syntax<'a>>,
}

#[derive(Serialize)]
struct StringConstant<'a> {
    declaration: usize,
    value: Syntax<'a>,
}

#[derive(Serialize)]
struct Call<'a> {
    kind: CallKind,
    callee: Syntax<'a>,
    span: Span,
    enclosing_declaration: Option<usize>,
    arguments: Vec<Argument<'a>>,
    has_string_like_argument: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum CallKind {
    Call,
    TaggedTemplate,
    Macro,
    Constructor,
}

#[derive(Serialize)]
pub(crate) struct Argument<'a> {
    pub label: Option<Syntax<'a>>,
    pub value: Syntax<'a>,
}

#[derive(Serialize)]
pub(crate) struct Syntax<'a> {
    kind: &'static str,
    text: &'a str,
    span: Span,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub swift: Option<crate::swift::Expression<'a>>,
}

#[derive(Serialize)]
pub(crate) struct Span {
    start_byte: usize,
    end_byte: usize,
    line: usize,
    column: usize,
    end_line: usize,
    end_column: usize,
}

impl Span {
    pub fn covering(first: Node<'_>, last: Node<'_>) -> Self {
        Self {
            end_byte: last.end_byte(),
            end_line: last.end_position().row + 1,
            end_column: last.end_position().column + 1,
            ..first.into()
        }
    }
}

impl From<Node<'_>> for Span {
    fn from(node: Node<'_>) -> Self {
        let start = node.start_position();
        let end = node.end_position();
        Self {
            start_byte: node.start_byte(),
            end_byte: node.end_byte(),
            line: start.row + 1,
            column: start.column + 1,
            end_line: end.row + 1,
            end_column: end.column + 1,
        }
    }
}

pub(crate) struct Extractor<'a> {
    pub deadline: &'a Deadline,
    source: &'a str,
    facts: FileFacts<'a>,
    scopes: Vec<(usize, usize)>,
}

impl<'a> Extractor<'a> {
    pub fn text(&self, node: Node<'_>) -> ScanResult<&'a str> {
        self.source
            .get(node.byte_range())
            .ok_or("INVALID_TREE_RANGE")
    }

    pub fn syntax(&self, node: Node<'_>) -> ScanResult<Syntax<'a>> {
        Ok(Syntax {
            kind: node.kind(),
            text: self.text(node)?,
            span: node.into(),
            swift: None,
        })
    }

    pub fn optional_syntax(&self, node: Option<Node<'_>>) -> ScanResult<Option<Syntax<'a>>> {
        node.filter(|node| !node.is_missing())
            .map(|node| self.syntax(node))
            .transpose()
    }

    fn enclosing_declaration(&self) -> Option<usize> {
        self.scopes.last().map(|&(_, id)| id)
    }

    pub fn declaration(
        &mut self,
        node: Node<'_>,
        name: Option<Node<'_>>,
        parameters: Vec<Parameter<'a>>,
        initializer: Option<Node<'_>>,
    ) -> ScanResult<usize> {
        let id = self.facts.declarations.len();
        self.facts.declarations.push(Declaration {
            kind: node.kind(),
            name: self.optional_syntax(name)?,
            enclosing_declaration: self.enclosing_declaration(),
            parameters,
            initializer: self.optional_syntax(initializer)?,
            span: node.into(),
        });
        Ok(id)
    }

    pub fn string_constant(&mut self, declaration: usize, value: Node<'_>) -> ScanResult<()> {
        let value = if self.facts.language == "swift" {
            crate::swift::string_syntax(self, value)?
        } else {
            self.syntax(value)?
        };
        self.facts
            .string_constants
            .push(StringConstant { declaration, value });
        Ok(())
    }

    pub fn module_fact(
        &mut self,
        is_export: bool,
        node: Node<'_>,
        source: Option<Node<'_>>,
    ) -> ScanResult<()> {
        let fact = ModuleFact {
            syntax: self.syntax(node)?,
            source: self.optional_syntax(source)?,
        };
        if is_export {
            self.facts.exports.push(fact);
        } else {
            self.facts.imports.push(fact);
        }
        Ok(())
    }

    pub fn call(
        &mut self,
        node: Node<'_>,
        kind: CallKind,
        callee: Node<'_>,
        arguments: Vec<Argument<'a>>,
        has_string_like_argument: bool,
    ) -> ScanResult<()> {
        self.facts.calls.push(Call {
            kind,
            callee: self.syntax(callee)?,
            span: node.into(),
            enclosing_declaration: self.enclosing_declaration(),
            arguments,
            has_string_like_argument,
        });
        Ok(())
    }
}

pub(crate) fn extract<'a>(
    language: Language,
    source: &'a str,
    root: Node<'_>,
    deadline: &'a Deadline,
) -> ScanResult<FileFacts<'a>> {
    let mut extractor = Extractor {
        deadline,
        source,
        facts: FileFacts {
            extractor_version: language.extractor_version(),
            language: language.tag(),
            has_syntax_errors: root.has_error(),
            declarations: Vec::new(),
            imports: Vec::new(),
            exports: Vec::new(),
            string_constants: Vec::new(),
            calls: Vec::new(),
        },
        scopes: Vec::new(),
    };

    let mut cursor = root.walk();
    let mut depth = 1;
    for _ in 0..MAX_TREE_NODES {
        deadline.check()?;
        if depth > MAX_TREE_DEPTH {
            return Err("TREE_TOO_DEEP");
        }
        let node = cursor.node();
        if node.is_named() && !node.is_extra() && !node.is_missing() {
            let scope = match language {
                Language::Swift => crate::swift::visit(&mut extractor, node)?,
                _ => crate::javascript::visit(&mut extractor, node)?,
            };
            if let Some(id) = scope {
                extractor.scopes.push((depth, id));
            }
        }
        if cursor.goto_first_child() {
            depth += 1;
            continue;
        }
        loop {
            if extractor.scopes.last().is_some_and(|&(at, _)| at == depth) {
                extractor.scopes.pop();
            }
            if cursor.goto_next_sibling() {
                break;
            }
            if !cursor.goto_parent() {
                return Ok(extractor.facts);
            }
            depth -= 1;
        }
    }
    Err("TOO_MANY_NODES")
}

pub(crate) fn children<'tree>(node: Node<'tree>) -> impl Iterator<Item = Node<'tree>> {
    let mut cursor = node.walk();
    let has_children = cursor.goto_first_child();
    let mut next = has_children.then(|| cursor.node());
    std::iter::from_fn(move || {
        let current = next?;
        next = cursor.goto_next_sibling().then(|| cursor.node());
        Some(current)
    })
}

pub(crate) fn semantic(node: &Node<'_>) -> bool {
    node.is_named() && !node.is_extra() && !node.is_missing()
}

pub(crate) fn child<'tree>(node: Node<'tree>, kind: &str) -> Option<Node<'tree>> {
    children(node).find(|node| node.kind() == kind && !node.is_missing())
}

pub(crate) fn string_like(root: Node<'_>, deadline: &Deadline) -> ScanResult<bool> {
    let mut cursor = root.walk();
    let mut depth = 1;
    loop {
        deadline.check()?;
        let node = cursor.node();
        let is_value = !matches!(cursor.field_name(), Some("key" | "condition"));
        if is_value
            && matches!(
                node.kind(),
                "string"
                    | "template_string"
                    | "line_string_literal"
                    | "multi_line_string_literal"
                    | "raw_string_literal"
            )
        {
            return Ok(true);
        }
        let visit_children = match node.kind() {
            "binary_expression" => node
                .child_by_field_name("operator")
                .is_some_and(|op| op.kind() == "+"),
            "additive_expression" => node
                .child_by_field_name("op")
                .is_some_and(|op| op.kind() == "+"),
            "ternary_expression"
            | "parenthesized_expression"
            | "tuple_expression"
            | "object"
            | "pair"
            | "dictionary_literal"
            | "as_expression"
            | "satisfies_expression"
            | "non_null_expression"
            | "spread_element" => true,
            _ => false,
        };
        if is_value && visit_children && cursor.goto_first_child() {
            depth += 1;
            if depth > MAX_TREE_DEPTH {
                return Err("TREE_TOO_DEEP");
            }
            continue;
        }

        while !cursor.goto_next_sibling() {
            if !cursor.goto_parent() {
                return Ok(false);
            }
            depth -= 1;
        }
    }
}
