from ChatToolContract import ChatToolCall, ChatToolKind
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from RecordJson import JsonValue

pub struct CodeSearchHit do
  path :: String
  line :: Int
  preview :: String
  commit_sha :: String
  permalink :: String
end deriving(Json)

pub type CodeSnippetState do
  SnippetsNotRequested
  NoSnippetHits
  SnippetsUnavailable(Int)
end

pub type CodeSearchResult do
  NoCodeRepository
  CodeSearchHits(List<CodeSearchHit>, CodeSnippetState)
end

struct SearchArguments do
  kind :: String
  query :: String
  path_glob :: String
  include_snippet :: Bool
end

fn ascii_letter(byte :: Int) -> Bool do
  (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
end

fn valid_glob(glob :: String) -> Bool do
  let bytes = Bytes.to_list(Bytes.from_utf8(glob))
  let drive = case bytes do
    letter :: 58 :: _ -> ascii_letter(letter)
    _ -> false
  end
  let parts = String.split(glob, "/")
  glob != "" && !drive && List.length(parts) <= 64
    && !List.any(bytes, fn byte -> byte < 32 || byte == 127 end)
    && !List.any(["[", "]", "{", "}", "(", ")", "^", "$", "|", "\\", "://"],
      fn token -> String.contains(glob, token) end)
    && !List.any(parts, fn part ->
      part == "" || part == "." || part == ".." || (part != "**" && String.contains(part, "**"))
    end)
end

fn arguments(invocation :: ChatToolCall) -> SearchArguments!String do
  if invocation.tool != SearchCode do
    return Err("invalid_code_search")
  end
  let kind = case Map.get(invocation.arguments, "kind") do
    JsonString(value) -> value
    _ -> return Err("invalid_code_search")
  end
  let query = case Map.get(invocation.arguments, "query") do
    JsonString(value) -> value
    _ -> return Err("invalid_code_search")
  end
  if String.trim(query) == "" || List.contains(Bytes.to_list(Bytes.from_utf8(query)), 0) do
    return Err("invalid_code_search")
  end
  let glob = if Map.has_key(invocation.arguments, "path_glob") do
    case Map.get(invocation.arguments, "path_glob") do
      JsonString(value) when valid_glob(value) -> value
      _ -> return Err("invalid_code_path_glob")
    end
  else
    ""
  end
  Ok(SearchArguments {
    kind: kind,
    query: query,
    path_glob: glob,
    include_snippet: Map.has_key(invocation.arguments, "include_snippet")
      && Map.get(invocation.arguments, "include_snippet") == JsonBool(true)
  })
end

fn permalink_byte(byte :: Int) -> String do
  if ascii_letter(byte) || (byte >= 48 && byte <= 57) || List.contains([45, 46, 47, 95, 126], byte) do
    let ascii = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
    String.slice(ascii, byte - 32, byte - 31)
  else
    let hex = "0123456789ABCDEF"
    let high = byte / 16
    let low = byte % 16
    "%#{String.slice(hex, high, high + 1)}#{String.slice(hex, low, low + 1)}"
  end
end

fn hit(row :: Map<String, String>) -> CodeSearchHit!String do
  let path = Map.get(row, "path")
  let line = Option.ok_or(String.to_int(Map.get(row, "line")), "code_search_unavailable")?
  let commit = Map.get(row, "commit_sha")
  let owner = Map.get(row, "owner_name")
  let repo = Map.get(row, "repo_name")
  let encoded_path = String.join(List.map(Bytes.to_list(Bytes.from_utf8(path)), permalink_byte), "")
  Ok(CodeSearchHit {
    path: path,
    line: line,
    preview: Map.get(row, "preview"),
    commit_sha: commit,
    permalink: "https://github.com/#{owner}/#{repo}/blob/#{commit}/#{encoded_path}#L#{line}"
  })
end

fn read(conn :: borrow PgConn, scope :: ChatToolScope, args :: SearchArguments) -> CodeSearchResult!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
  let _ = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "chat_scope_denied" end)?
  let project = "#{scope.project_id}"
  let linked = Pg.query(conn, "SELECT 1 FROM public.project_repositories WHERE project_id = $1::bigint LIMIT 1", [project])?
  if List.length(linked) == 0 do
    return Ok(NoCodeRepository)
  end
  let rows = Pg.query(conn,
    "SELECT * FROM public.chat_search_code($1::bigint, $2::bigint, $3, $4, $5)",
    [project, "#{scope.cutoff_ns}", args.kind, args.query, args.path_glob])?
  let hits = for row in rows do
    hit(row)?
  end
  let snippets = if !args.include_snippet do
    SnippetsNotRequested
  else if List.length(hits) == 0 do
    NoSnippetHits
  else
    SnippetsUnavailable(List.length(List.take(hits, 3)))
  end
  Ok(CodeSearchHits(hits, snippets))
end

pub fn run_search_code(pool :: PoolHandle,
  scope :: ChatToolScope,
  invocation :: ChatToolCall) -> CodeSearchResult!String do
  let args = arguments(invocation)?
  case Repo.transaction(pool, fn(conn :: borrow PgConn) do read(conn, scope, args) end) do
    Ok(result) -> Ok(result)
    Err("chat_scope_denied") -> Err("chat_scope_denied")
    Err(_) -> Err("code_search_unavailable")
  end
end

## This is data for the chat context fence and redaction guard.
pub fn code_search_model_data(result :: CodeSearchResult) -> Json do
  case result do
    NoCodeRepository -> json { code: "no_code_repository", message: "This project has no connected repository." }
    CodeSearchHits(hits, snippets) ->
      let (status, candidates) = case snippets do
        SnippetsNotRequested -> ("not_requested", 0)
        NoSnippetHits -> ("no_hits", 0)
        SnippetsUnavailable(count) -> ("unavailable", count)
      end
      json { hits: hits, snippet_status: status, snippet_candidate_count: candidates }
  end
end
