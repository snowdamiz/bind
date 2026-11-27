import JsSkeleton
from JsSkeleton import Style
from Source import SourceRef, Span
import SwiftSkeleton
from SwiftFacts import decode_file_facts
from SwiftSkeleton import SwiftSegment, MessageStyle, Completeness
from Indexing import ExtractedFile, ResolvedFile

fn strings_array(items :: List<String>) -> Json!String do
  Json.parse("[" <> String.join(items, ",") <> "]")
end

fn callsite(path :: String,
  resolve_hash :: String,
  logger :: String,
  line :: Int,
  column :: Int,
  completeness :: String,
  segments :: List<String>,
  holes :: List<String>) -> ResolvedFile!String do
  let empty :: List<String> = []
  let row = json {
    site_id: "18446744073709551615",
    line: line,
    end_line: line,
    column: column,
    symbol: "fixture",
    logger: logger,
    sink_chain: empty,
    recognized_by: "bound",
    kind: "text",
    skeleton: strings_array(segments)?,
    holes: strings_array(holes)?,
    payload_keys: strings_array([])?,
    skeleton_hash: "9223372036854775808",
    completeness: completeness,
    flags: empty
  }
  Ok(ResolvedFile {
    path: path,
    resolve_hash: resolve_hash,
    callsites: strings_array([Json.encode(row)])?
  })
end

pub fn mixed_js(file :: ExtractedFile,
  source :: Bytes,
  indexer_version :: Int) -> ResolvedFile!String do
  let decoded = JsSkeleton.decode_file(file.file.path,
    source,
    Bytes.from_utf8(Json.encode(file.facts)))?
  let results = JsSkeleton.reconstruct(decoded, 0, Style.Console, [], [])?
  if List.length(results) != 1 do
    return Err("expected one TypeScript skeleton")
  end
  let result = List.head(results)
  let encoded = Json.parse(Json.encode(result.skeleton))?
  let segments = for at in 0..Json.array_length(encoded)? do
    let segment = Json.array_get(encoded, at)?
    let field = Json.array_get(Json.object_get(segment, "fields")?, 0)?
    case Json.as_string(Json.object_get(segment, "tag")?)? do
      "Lit" -> Json.encode(json { lit: Json.as_string(field)? })
      "HoleIndex" -> Json.encode(json { hole: Json.as_int(field)? })
      _ -> return Err("unknown TypeScript segment")
    end
  end
  let holes = for hole in result.holes do
    Json.encode(json { n: hole.n, expr: hole.expr, origin: hole.origin })
  end
  callsite(file.file.path,
    if indexer_version == 1 do
      "a001"
    else
      "a002"
    end,
    "console.info",
    result.callsite.span.line,
    result.callsite.span.column,
    result.completeness,
    segments,
    holes)
end

pub fn mixed_swift(file :: ExtractedFile, indexer_version :: Int) -> ResolvedFile!String do
  let facts = decode_file_facts(file.file.path, Bytes.from_utf8(Json.encode(file.facts)))?
  let result = SwiftSkeleton.reconstruct_swift(facts, 0, 0, OsLogger, None)?
  let segments = for part in result.segments do
    case part do
      Lit(text) -> Json.encode(json { lit: text })
      HoleRef(n) -> Json.encode(json { hole: n })
    end
  end
  let holes = for hole in result.holes do
    Json.encode(json { n: hole.n, expr: hole.expr, origin: hole.origin, privacy: hole.privacy })
  end
  let completeness = case result.completeness do
    Full -> "full"
    Partial -> "partial"
    Opaque -> "opaque"
  end
  callsite(file.file.path,
    if indexer_version == 1 do
      "a001"
    else
      "a002"
    end,
    "os.Logger.info",
    result.call_span.line,
    result.call_span.column,
    completeness,
    segments,
    holes)
end
