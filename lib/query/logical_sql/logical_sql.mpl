from Catalog.QueryCatalog import QueryCatalog

from LogicalSql.Ast import Ast, check_assembled, parse_ast, referenced_views
from LogicalSql.Model import ModelSelect, model_select
from LogicalSql.Prelude import LogicalSqlScope, ViewPrelude, compile_prelude, view_names
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import QueryParameter

fn post_sql(reader :: ClickHouseLogReader, project :: Int, sql :: String, parameters :: List<QueryParameter>,
  format :: String, timeout :: Int, max_bytes :: Int, stage :: String) -> String!String do
  let request = scoped_log_request(reader, project, timeout, max_bytes)
    |> Http.query("database", "default")
    |> Http.header("X-ClickHouse-Format", format)
  let bound = List.reduce(parameters, request,
    fn handle, binding -> Http.query(handle, binding.name, binding.value) end)
  case Http.send(Http.body(bound, sql)) do
    Ok(response) when response.status == 200 -> Ok(response.body)
    Ok(response) -> Err("ClickHouse #{stage} failed: HTTP #{response.status}")
    Err(_) -> Err("ClickHouse #{stage} transport failed")
  end
end

fn explain(reader :: ClickHouseLogReader, project :: Int, sql :: String,
  parameters :: List<QueryParameter>, stage :: String) -> Ast!String do
  let body = post_sql(reader, project, "EXPLAIN AST\n" <> sql, parameters, "TabSeparatedRaw", 2000, 1_048_576, stage)?
  parse_ast(body)
end

fn assemble(model :: ModelSelect, prelude :: ViewPrelude) -> String do
  if prelude.sql == "" do
    return model.sql
  end
  if List.length(model.ctes) == 0 do
    "WITH " <> prelude.sql <> "\n" <> model.sql
  else
    "WITH " <> prelude.sql <> ",\n" <> String.slice(model.sql, 4, String.length(model.sql))
  end
end

## Call with the service-owned bind_chat reader and a named catalog, visibility
## snapshot, and fresh deletion journal resolved under the same authorization.
## Only model_sql comes from the model. The result is bounded ClickHouse JSONCompact.
pub fn run_logical_sql(reader :: ClickHouseLogReader, scope :: LogicalSqlScope,
  model_sql :: String) -> Json!String do
  if reader.user != "bind_chat" || String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#") do
    return Err("logical SQL requires the bind_chat reader and an HTTP endpoint without parameters")
  end
  let model = model_select(model_sql)?
  let views = view_names(scope)?
  let project = scope.catalog.project_id
  let model_ast = explain(reader, project, model.sql, [], "model AST")?
  let referenced = referenced_views(model_ast, model, Set.from_list(List.map(views, fn view -> view.name end)))?
  let prelude = compile_prelude(scope, views, referenced)?
  let assembled = assemble(model, prelude)
  if Bytes.length(Bytes.from_utf8(assembled)) + 12 > 196608 do
    return Err("logical SQL exceeds the ClickHouse SQL body budget")
  end
  let assembled_ast = explain(reader, project, assembled, prelude.parameters, "assembled AST")?
  check_assembled(assembled_ast, model_ast, prelude.tables, List.length(model.ctes) != 0)?
  let body = post_sql(reader, project, assembled, prelude.parameters, "JSONCompact", 12000, 8_388_608, "logical query")?
  Result.map_err(Json.parse(body), fn _ -> "invalid ClickHouse logical query result" end)
end
