from Bindings.Treesitter import scan_file

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn print_facts(language :: String) do
  let source = require(File.read_bytes("tests/fixtures/calls.#{language}", 0, 65536))
  let facts = require(scan_file(language, source))
  println(require(Bytes.to_utf8(facts)))
end

fn main() do
  print_facts("ts")
  print_facts("tsx")
  print_facts("js")
  print_facts("jsx")
  print_facts("swift")
end
