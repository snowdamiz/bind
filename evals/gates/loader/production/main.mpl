import ProductionGate

fn read_lines(path :: String) -> Result<List<String>, String> do
  let contents = File.read(path)?
  if !String.ends_with(contents, "\n") do
    return Err("missing final newline in #{path}")
  end
  let lines = String.split(contents, "\n")
  Ok(List.take(lines, List.length(lines) - 1))
end

fn replay(dir :: String, shard :: String) -> Result<String, String> do
  let catalog = read_lines("#{dir}/templates.tsv")?
  if List.length(catalog) != 500 do
    return Err("expected 500 templates")
  end
  let compiled = ProductionGate.compile_catalog(catalog)?
  let lines = read_lines("#{dir}/#{shard}.log")?
  let expected = read_lines("#{dir}/#{shard}.tsv")?
  let count = List.length(lines)
  if count == 0 || List.length(expected) != count do
    return Err("line count differs from the manifest or is zero")
  end
  let started = Monotonic.now_nanos()
  let actual = for line in lines do
    ProductionGate.render_row(compiled, line)?
  end
  let elapsed = Monotonic.now_nanos() - started
  let misses = List.length(List.filter(actual, fn row -> row == "-" end))
  let errors = List.length(for i in 0..count when List.get(actual, i) != List.get(expected, i) do
    i
  end)
  let digest = Bytes.to_hex(Crypto.sha256(Bytes.from_utf8(String.join(actual, "\n") <> "\n")))
  Ok("production #{count} #{count - misses} #{misses} #{errors} #{elapsed} #{digest}")
end

fn main() do
  let args = Env.args()
  if List.length(args) != 3 do
    println("error: expected corpus directory and shard number")
  else
    case replay(List.get(args, 1), List.get(args, 2)) do
      Ok(result) -> println(result)
      Err(reason) -> println("error: #{reason}")
    end
  end
end
