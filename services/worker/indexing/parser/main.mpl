from Launcher import parser_limits, read_source
from Bindings.Treesitter import scan_file

fn parse_source(language :: String) -> String!String do
  let source = read_source()?
  case scan_file(language, source) do
    Ok(facts) -> Bytes.to_utf8(facts)
    Err(error) ->
      case error do
        "SOURCE_TOO_LARGE" -> Ok("null")
        "LINE_TOO_LONG" -> Ok("null")
        "INVALID_UTF8" -> Ok("null")
        "TREE_TOO_DEEP" -> Ok("null")
        "TOO_MANY_NODES" -> Ok("null")
        "OUTPUT_TOO_LARGE" -> Ok("null")
        _ -> Err(error)
      end
  end
end

fn main() do
  if parser_limits() != 0 do
    Process.exit(2)
  end
  case parse_source(List.get(Env.args(), 1)) do
    Ok(result) -> println(result)
    Err("SCAN_TIMEOUT") -> Process.exit(124)
    Err(_) -> Process.exit(1)
  end
end
