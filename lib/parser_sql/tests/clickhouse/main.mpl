from ParserSql import SqlField, compile_parser_sql

fn render_field(field :: SqlField) -> String do
  Json.encode(json {
    name: field.name,
    kind: field.kind,
    value_sql: field.value_sql,
    status_sql: field.status_sql,
    detail_sql: field.detail_sql
  })
end

fn emit(input :: Json, index :: Int) -> Unit!String do
  let value = Json.array_get(input, index)?
  let spec = Json.as_string(value)?
  case compile_parser_sql(spec) do
    Err(error) -> println(Json.encode(json { error: error }))
    Ok(plan) ->
      println(Json.encode(json {
        with_sql: plan.with_sql,
        from_sql: plan.from_sql,
        matched_sql: plan.matched_sql,
        fields: List.map(plan.fields, render_field),
        spec_hex: plan.spec_hex,
        uses_hash: plan.uses_hash
      }))
  end
  Ok(())
end

fn run(filename :: String) -> Unit!String do
  let text = File.read(filename)?
  let input = Json.parse(text)?
  let count = Json.array_length(input)?
  for index in 0..count do
    emit(input, index)?
  end
  Ok(())
end

fn main() do
  let args = Env.args()
  if List.length(args) != 2 do
    io_eprintln("usage: parser-sql-fixture SPECS.json")
    Process.exit(2)
  end
  case run(List.get(args, 1)) do
    Ok(_) -> ()
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
  end
end
