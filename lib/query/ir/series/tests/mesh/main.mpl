from Ir.Series.SeriesIr import decode_series_ir, measure_names

fn main() do
  let body = File.read(List.get(Env.args(), 1))
  case decode_series_ir(Result.unwrap_or(body, ""), 1_796_000_000_000_000_000) do
    Ok(ir) -> println(String.join(measure_names(ir), ","))
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
