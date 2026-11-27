mod facts;
mod ffi;
mod javascript;
mod swift;

use std::io::{self, Write};
use std::ops::ControlFlow;
use std::time::{Duration, Instant};

use tree_sitter::{ParseOptions, ParseState, Parser, Tree};

const MAX_SOURCE_BYTES: usize = 512 * 1024;
const MAX_LINE_CHARS: usize = 2000;
const MAX_TREE_DEPTH: usize = 256;
const MAX_TREE_NODES: usize = 100_000;
const MAX_OUTPUT_BYTES: usize = 4 * 1024 * 1024;
const SCAN_TIMEOUT: Duration = Duration::from_secs(2);

type ScanResult<T> = Result<T, &'static str>;

#[derive(Clone, Copy)]
enum Language {
    TypeScript,
    Tsx,
    JavaScript,
    Jsx,
    Swift,
}

impl Language {
    fn from_tag(tag: &[u8]) -> ScanResult<Self> {
        match tag {
            b"ts" => Ok(Self::TypeScript),
            b"tsx" => Ok(Self::Tsx),
            b"js" => Ok(Self::JavaScript),
            b"jsx" => Ok(Self::Jsx),
            b"swift" => Ok(Self::Swift),
            _ => Err("UNSUPPORTED_LANGUAGE"),
        }
    }

    fn tag(self) -> &'static str {
        match self {
            Self::TypeScript => "ts",
            Self::Tsx => "tsx",
            Self::JavaScript => "js",
            Self::Jsx => "jsx",
            Self::Swift => "swift",
        }
    }

    fn extractor_version(self) -> u32 {
        match self {
            Self::Swift => 2,
            _ => 1,
        }
    }

    fn grammar(self) -> tree_sitter::Language {
        match self {
            Self::TypeScript => tree_sitter_typescript::LANGUAGE_TYPESCRIPT,
            Self::Tsx => tree_sitter_typescript::LANGUAGE_TSX,
            Self::JavaScript | Self::Jsx => tree_sitter_javascript::LANGUAGE,
            Self::Swift => tree_sitter_swift::LANGUAGE,
        }
        .into()
    }
}

struct Deadline(Instant);

impl Deadline {
    fn expired(&self) -> bool {
        Instant::now() >= self.0
    }

    fn check(&self) -> ScanResult<()> {
        if self.expired() {
            return Err("SCAN_TIMEOUT");
        }
        Ok(())
    }
}

fn parse(language: Language, source: &str, mut stop: impl FnMut() -> bool) -> ScanResult<Tree> {
    let mut parser = Parser::new();
    parser
        .set_language(&language.grammar())
        .map_err(|_| "GRAMMAR_UNAVAILABLE")?;
    let mut progress = |_: &ParseState| {
        if stop() {
            ControlFlow::Break(())
        } else {
            ControlFlow::Continue(())
        }
    };
    let tree = parser.parse_with_options(
        &mut |offset, _| source.as_bytes().get(offset..).unwrap_or_default(),
        None,
        Some(ParseOptions::new().progress_callback(&mut progress)),
    );
    tree.ok_or("PARSE_CANCELLED")
}

fn scan(language: Language, source: &[u8], deadline: Deadline) -> ScanResult<Vec<u8>> {
    deadline.check()?;
    if source.len() > MAX_SOURCE_BYTES {
        return Err("SOURCE_TOO_LARGE");
    }
    let source = std::str::from_utf8(source).map_err(|_| "INVALID_UTF8")?;
    for line in source.split('\n') {
        if line.strip_suffix('\r').unwrap_or(line).chars().count() > MAX_LINE_CHARS {
            return Err("LINE_TOO_LONG");
        }
    }
    deadline.check()?;
    let tree = parse(language, source, || deadline.expired());
    deadline.check()?;
    let tree = tree?;
    let facts = facts::extract(language, source, tree.root_node(), &deadline);
    drop(tree);
    deadline.check()?;
    let facts = facts?;
    let mut output = Output {
        bytes: Vec::new(),
        deadline: &deadline,
    };
    let serialized = serde_json::to_writer(&mut output, &facts);
    deadline.check()?;
    if let Err(err) = serialized {
        return Err(
            if err.io_error_kind() == Some(io::ErrorKind::FileTooLarge) {
                "OUTPUT_TOO_LARGE"
            } else {
                "ENCODE_FAILED"
            },
        );
    }
    Ok(output.bytes)
}

struct Output<'a> {
    bytes: Vec<u8>,
    deadline: &'a Deadline,
}

impl Write for Output<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.deadline.expired() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        if bytes.len() > MAX_OUTPUT_BYTES - self.bytes.len() {
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        self.bytes.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests;
