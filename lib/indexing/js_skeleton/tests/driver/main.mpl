from Bindings.Treesitter import scan_file
from FileFacts import JsFile
from Resolution import ModuleLink
from JsSkeleton import Style, decode_file, reconstruct, module_link

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn load(path :: String) -> JsFile do
  let source = require(File.read_bytes(path, 0, 65536))
  let language = List.last(String.split(path, "."))
  let facts = require(scan_file(language, source))
  require(decode_file(path, source, facts))
end

fn main() do
  let args = Env.args()
  let path = List.get(args, 1)
  let style = case List.get(args, 2) do
    "console" -> Style.Console
    "pino" -> Style.Pino
    "winston" -> Style.Winston
    "splat" -> Style.WinstonSplat
    _ -> Style.Message
  end
  let file = load(path)
  let links :: List<ModuleLink> = List.map(List.drop(args, 3),
    fn raw do
      let fields = String.split(raw, "|")
      module_link(List.get(fields, 0), List.get(fields, 1), List.get(fields, 2))
    end)
  let targets = List.map(links, fn item -> item.to_path end)
  let files = List.map(Set.to_list(Set.from_list(targets)), load)
  let results = for index in 0..List.length(file.facts.calls) do
    let fact = List.get(file.facts.calls, index)
    if List.contains(["logger.info", "console.log"], fact.callee.text) do
      require(reconstruct(file, index, style, files, links))
    else
      []
    end
  end
  println(Json.encode(List.flatten(results)))
end
