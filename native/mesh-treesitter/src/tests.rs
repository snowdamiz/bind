use serde_json::Value;

use super::*;

fn run(language: Language, source: &[u8]) -> ScanResult<Vec<u8>> {
    scan(language, source, Deadline(Instant::now() + SCAN_TIMEOUT))
}

fn json(language: Language, source: &str) -> Value {
    serde_json::from_slice(&run(language, source.as_bytes()).unwrap()).unwrap()
}

fn entries<'a>(facts: &'a Value, name: &str) -> &'a [Value] {
    facts[name].as_array().unwrap()
}

fn calls(facts: &Value) -> Vec<(&str, bool)> {
    entries(facts, "calls")
        .iter()
        .map(|call| {
            (
                call["callee"]["text"].as_str().unwrap(),
                call["has_string_like_argument"].as_bool().unwrap(),
            )
        })
        .collect()
}

fn named<'a>(facts: &'a Value, name: &str) -> &'a Value {
    entries(facts, "declarations")
        .iter()
        .find(|declaration| declaration["name"]["text"] == name)
        .unwrap()
}

#[test]
fn typescript_extracts_wrapper_inputs_and_tagged_calls() {
    let facts = json(
        Language::TypeScript,
        include_str!("../tests/fixtures/calls.ts"),
    );
    assert_eq!(facts["has_syntax_errors"], false);
    assert_eq!(entries(&facts, "imports")[0]["source"]["text"], "\"pino\"");
    assert_eq!(entries(&facts, "exports")[0]["source"]["text"], "\"./log\"");
    let constants = entries(&facts, "string_constants");
    assert_eq!(constants.len(), 2);
    assert_eq!(constants[0]["value"]["text"], "\"checkout started\"");
    assert_eq!(constants[1]["value"]["text"], "{ saved: \"saved\" }");
    let complete = named(&facts, "complete");
    let outer = complete["enclosing_declaration"].as_u64().unwrap() as usize;
    assert_eq!(facts["declarations"][outer]["name"]["text"], "Checkout");
    assert_eq!(complete["parameters"][0]["syntax"]["text"], "id: string");
    assert_eq!(
        complete["parameters"][1]["default_value"]["text"],
        "\"ready\""
    );
    assert_eq!(
        calls(&facts),
        [
            ("pino", false),
            ("logger.info", true),
            ("logger.info", false),
            ("log.info", true),
            ("logger.info", false),
            ("console.warn", true),
        ]
    );
    let raw = entries(&facts, "calls");
    let scope = raw[1]["enclosing_declaration"].as_u64().unwrap() as usize;
    assert_eq!(&facts["declarations"][scope], complete);
    assert_eq!(raw[1]["span"]["line"], 9);
    assert_eq!(raw[1]["span"]["column"], 5);
    assert_eq!(raw[3]["kind"], "tagged_template");
    assert_eq!(raw[3]["arguments"][0]["value"]["text"], "`saved ${id}`");
    let arrow_scope = raw[5]["enclosing_declaration"].as_u64().unwrap() as usize;
    assert_eq!(facts["declarations"][arrow_scope]["name"]["text"], "notify");
}

#[test]
fn tsx_and_jsx_extract_calls_inside_markup_with_byte_columns() {
    let tsx = json(Language::Tsx, include_str!("../tests/fixtures/calls.tsx"));
    assert_eq!(tsx["has_syntax_errors"], false);
    assert_eq!(calls(&tsx), [("logger?.info", true)]);
    let raw = &entries(&tsx, "calls")[0];
    assert_eq!(raw["arguments"][0]["value"]["text"], "\"order \" + order");
    assert_eq!(
        named(&tsx, "Checkout")["parameters"][0]["name"]["text"],
        "{ order }"
    );

    let source = include_str!("../tests/fixtures/calls.jsx");
    let jsx = json(Language::Jsx, source);
    assert_eq!(jsx["language"], "jsx");
    assert_eq!(jsx["has_syntax_errors"], false);
    assert_eq!(calls(&jsx), [("console.log", true)]);
    let raw = &entries(&jsx, "calls")[0];
    let offset = source.find("console.log").unwrap();
    assert_eq!(raw["span"]["start_byte"], offset);
    assert_eq!(raw["span"]["column"], offset + 1);
    let end = raw["span"]["end_byte"].as_u64().unwrap() as usize;
    assert_eq!(&source[offset..end], "console.log(\"ready\", icon)");
}

#[test]
fn javascript_extracts_esm_commonjs_and_object_arguments() {
    let facts = json(
        Language::JavaScript,
        include_str!("../tests/fixtures/calls.js"),
    );
    assert_eq!(facts["has_syntax_errors"], false);
    let imports = entries(&facts, "imports");
    assert_eq!(imports.len(), 2);
    assert_eq!(imports[0]["source"]["text"], "\"./logger\"");
    assert_eq!(imports[1]["source"]["text"], "\"./audit\"");
    assert_eq!(
        entries(&facts, "exports")[0]["syntax"]["text"],
        "exports.title = TITLE"
    );
    assert_eq!(
        entries(&facts, "exports")[1]["syntax"]["text"],
        "export { TITLE as title };"
    );
    assert_eq!(
        named(&facts, "update")["parameters"][1]["default_value"]["text"],
        "\"ready\""
    );
    assert_eq!(
        calls(&facts),
        [
            ("require", true),
            ("import", true),
            ("console.info", true),
            ("send", false),
            ("info", true),
            ("format", true),
        ]
    );
    assert_eq!(
        entries(&facts, "calls")[4]["arguments"][0]["value"]["text"],
        "{ message: \"object log\", id }"
    );
}

#[test]
fn javascript_tracks_static_commonjs_exports() {
    let facts = json(
        Language::JavaScript,
        r#"module.exports = run; module['exports'].wrap = wrap; module[exports] = local;"#,
    );
    let exports: Vec<_> = entries(&facts, "exports")
        .iter()
        .map(|item| item["syntax"]["text"].as_str().unwrap())
        .collect();
    assert_eq!(
        exports,
        ["module.exports = run", "module['exports'].wrap = wrap"]
    );
}

#[test]
fn swift_extracts_labels_defaults_constants_macros_and_interpolation() {
    let facts = json(
        Language::Swift,
        include_str!("../tests/fixtures/calls.swift"),
    );
    assert_eq!(facts["has_syntax_errors"], false);
    assert_eq!(entries(&facts, "imports")[0]["source"]["text"], "os");
    assert_eq!(
        entries(&facts, "exports")[0]["source"]["text"],
        "Foundation"
    );
    let constants = entries(&facts, "string_constants");
    let values: Vec<_> = constants
        .iter()
        .map(|item| item["value"]["text"].as_str().unwrap())
        .collect();
    assert_eq!(values, ["\"checkout started\"", "\"saved\"", "\"failed\""]);
    let function = named(&facts, "complete");
    let params = entries(function, "parameters");
    assert_eq!(params[0]["name"]["text"], "id");
    assert_eq!(params[0]["label"]["text"], "_");
    assert_eq!(params[1]["default_value"]["text"], "\"ready\"");
    assert_eq!(params[2]["default_value"]["text"], "#fileID");
    assert_eq!(params[3]["default_value"]["text"], "#line");
    assert_eq!(
        calls(&facts),
        [
            ("log.info", true),
            ("logger.info", true),
            ("os_log", true),
            ("Bind.log", false),
            ("observe", true),
            ("print", true),
            ("log", true),
            ("console", true),
        ]
    );
    let raw = entries(&facts, "calls");
    assert_eq!(
        raw[1]["arguments"][0]["value"]["text"],
        r#""order \(id, privacy: .private)""#
    );
    assert_eq!(raw[1]["arguments"][1]["label"]["text"], "metadata");
    assert_eq!(
        raw[2]["arguments"][0]["value"]["kind"],
        "raw_string_literal"
    );
    assert_eq!(raw[4]["arguments"][1]["value"]["kind"], "lambda_literal");
    assert_eq!(raw[6]["kind"], "macro");
    assert_eq!(
        raw[7]["arguments"][0]["value"]["kind"],
        "multi_line_string_literal"
    );
}

#[test]
fn validates_utf8_and_inclusive_input_limits() {
    assert_eq!(run(Language::JavaScript, b"\xff"), Err("INVALID_UTF8"));
    let line_at_limit = format!("//{}\r\n", "é".repeat(MAX_LINE_CHARS - 2));
    assert!(run(Language::JavaScript, line_at_limit.as_bytes()).is_ok());
    let line_over_limit = format!("//{}\n", "é".repeat(MAX_LINE_CHARS - 1));
    assert_eq!(
        run(Language::JavaScript, line_over_limit.as_bytes()),
        Err("LINE_TOO_LONG")
    );

    let line = format!("//{}\n", "a".repeat(1021));
    let at_limit = line.repeat(MAX_SOURCE_BYTES / line.len());
    assert_eq!(at_limit.len(), MAX_SOURCE_BYTES);
    assert!(run(Language::JavaScript, at_limit.as_bytes()).is_ok());
    assert_eq!(
        run(Language::JavaScript, format!("{at_limit}\n").as_bytes()),
        Err("SOURCE_TOO_LARGE")
    );
}

#[test]
fn returns_recovered_facts_and_accepts_an_empty_file() {
    let facts = json(Language::TypeScript, "logger.info(\"before\");\nconst =");
    assert_eq!(facts["has_syntax_errors"], true);
    assert_eq!(calls(&facts), [("logger.info", true)]);
    let facts = json(Language::TypeScript, "");
    assert_eq!(facts["has_syntax_errors"], false);
    assert!(calls(&facts).is_empty());
}

#[test]
fn rejects_deep_wide_and_high_expansion_trees() {
    let nested = format!(
        "{}0{}",
        "(".repeat(MAX_TREE_DEPTH),
        ")".repeat(MAX_TREE_DEPTH)
    );
    assert_eq!(
        run(Language::JavaScript, nested.as_bytes()),
        Err("TREE_TOO_DEEP")
    );
    let wide = ";\n".repeat(MAX_TREE_NODES);
    assert_eq!(
        run(Language::JavaScript, wide.as_bytes()),
        Err("TOO_MANY_NODES")
    );
    let payload = format!("{}\n", "x".repeat(1800)).repeat(40);
    let many_spans = format!("{}`{payload}`{}", "f(\n".repeat(80), ")\n".repeat(80));
    assert_eq!(
        run(Language::JavaScript, many_spans.as_bytes()),
        Err("OUTPUT_TOO_LARGE")
    );
}

#[test]
fn cancels_the_real_parser_in_each_grammar() {
    for language in [
        Language::TypeScript,
        Language::Tsx,
        Language::JavaScript,
        Language::Swift,
    ] {
        let source = "log(\"message\");\n".repeat(2000);
        let mut progress = 0;
        let result = parse(language, &source, || {
            progress += 1;
            progress == 2
        });
        assert!(matches!(result, Err("PARSE_CANCELLED")));
        assert_eq!(progress, 2);
        assert!(run(language, b"log(\"next file\")").is_ok());
    }
    assert_eq!(
        scan(Language::JavaScript, b"", Deadline(Instant::now())),
        Err("SCAN_TIMEOUT")
    );
}
