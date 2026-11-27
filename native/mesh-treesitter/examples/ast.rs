fn main() {
    let swift = r##"
import os
struct Service {
    func start() {
        logger.info("ready")
        self.logger?.info("ready")
        os.Logger.error("ready")
        Bind.log("what")
        #log("macro")
        os_log("some %@", item, type: .info)
        NSLog("legacy")
        DDLogWarn("warning")
        log.info("value \(item)", metadata: ["k": "v"])
    }
    init() { print("no") }
}
"##;
    let js = r#"
function start() {
    console?.log?.(`hello ${name}`);
    log.info`hello ${name}`;
    winston.info({ first: "world" }, "hello");
    logger.info("order " + name);
    logger.info(enabled ? "yes" : "no");
}
const title = () => console.info("title");
class Widgets { run() { console.warn("done"); } }
"#;
    for (lang, source) in [
        (tree_sitter_swift::LANGUAGE, swift),
        (tree_sitter_typescript::LANGUAGE_TYPESCRIPT, js),
    ] {
        let mut parser = tree_sitter::Parser::new();
        parser.set_language(&lang.into()).unwrap();
        println!("{}", parser.parse(source, None).unwrap().root_node().to_sexp());
    }
}
