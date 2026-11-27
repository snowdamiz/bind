from Catalog.QueryCatalog import CatalogRequest, QueryCatalog, read_query_catalog
from ChatToolScope import ChatToolScope
from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot, read_scoped_event_visibility
from LogicalSql.Ast import Ast, check_assembled, parse_ast, referenced_views
from LogicalSql.Model import model_select
from LogicalSql.Prelude import LogicalEventName, LogicalFieldName, LogicalSqlScope, compile_prelude, view_names
from Logs import ClickHouseLogReader, scoped_log_request
from QueryAuthority import RunQueryBasis, begin_query_read, require_query_basis
from QueryBudget import RunQueryFailure, query_scope_denied, query_timeout, query_unavailable, run_query_failure
from QueryExecution import ScopedQuery
from QueryRelation import QueryParameter, QueryWindow, ScopedRelation

fn invalid_sql() -> RunQueryFailure do
  run_query_failure("invalid_query", "arguments.sql", "Use a supported SELECT over the project's logical views with absolute time expressions.")
end

fn catalog_names(pool :: PoolHandle, scope :: ChatToolScope, basis :: RunQueryBasis) -> List<LogicalEventName>!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    begin_query_read(conn)?
    require_query_basis(conn, scope, basis)?
    let rows = Pg.query(conn, """
      SELECT left(id, 129) AS id, storage_id::text, left(name, 124) AS name
      FROM public.registry_event_types WHERE project_id = $1::bigint
      ORDER BY id COLLATE "C" LIMIT 65
      """, ["#{scope.project_id}"])?
    let events = for row in rows do
      LogicalEventName { id: Map.get(row, "id"), name: Map.get(row, "name"),
        storage_id: U64.parse(Map.get(row, "storage_id"))?, fields: [] }
    end
    Ok(events)
  end)
end

fn catalog_details(pool :: PoolHandle, scope :: ChatToolScope, basis :: RunQueryBasis,
  events :: List<String>) -> (List<Map<String, String>>, EventVisibilitySnapshot)!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    begin_query_read(conn)?
    require_query_basis(conn, scope, basis)?
    let rows = Pg.query(conn, """
      SELECT event_type_id, left(id, 129) AS id, left(name, 129) AS name
      FROM public.registry_fields
      WHERE project_id = $1::bigint AND retired_at IS NULL
        AND event_type_id IN (SELECT jsonb_array_elements_text($2::jsonb))
      ORDER BY id COLLATE "C" LIMIT 33
      """, ["#{scope.project_id}", "[" <> String.join(List.map(events, fn name -> Json.encode_string(name) end), ",") <> "]"])?
    let visibility = read_scoped_event_visibility(conn, scope.project_id, false)?
    Ok((rows, visibility))
  end)
end

fn clock_free(node :: Ast) -> Bool do
  if node.kind == "Function" && List.contains(["now", "now64", "today", "yesterday"], node.value) do
    return false
  end
  List.all(node.children, fn child -> clock_free(child) end)
end

fn explain(reader :: ClickHouseLogReader, project :: Int, sql :: String,
  bindings :: List<QueryParameter>, deadline_ns :: Int, model :: Bool) -> Ast!RunQueryFailure do
  let remaining = (deadline_ns - Monotonic.now_nanos()) / 1_000_000
  if remaining <= 0 do
    return Err(query_timeout())
  end
  let request = scoped_log_request(reader, project, Math.min(2000, remaining), 1_048_576)
    |> Http.query("database", "default")
    |> Http.header("X-ClickHouse-Format", "TabSeparatedRaw")
    |> Http.body("EXPLAIN AST\n" <> sql)
  let bound = List.reduce(bindings, request,
    fn handle, binding -> Http.query(handle, binding.name, binding.value) end)
  let validation_error = if model do invalid_sql() else query_unavailable() end
  case Http.send(bound) do
    Ok(response) ->
      if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
        return Err(validation_error)
      end
      Result.map_err(parse_ast(response.body), fn _ -> validation_error end)
    Err(error) ->
      if String.starts_with(error, "TIMEOUT_") || Monotonic.now_nanos() >= deadline_ns do
        Err(query_timeout())
      else
        Err(query_unavailable())
      end
  end
end

pub fn prepare_chat_sql(pool :: PoolHandle, reader :: ClickHouseLogReader, scope :: ChatToolScope,
  basis :: RunQueryBasis, journal :: EventDeletionJournal, sql :: String, deadline_ns :: Int) -> ScopedQuery!RunQueryFailure do
  let model = Result.map_err(model_select(sql), fn _ -> invalid_sql() end)?
  let project = scope.project_id
  let inventory = Result.map_err(catalog_names(pool, scope, basis), query_scope_denied)?
  let ids = List.map(inventory, fn event -> event.storage_id end)
  let empty_catalog = QueryCatalog { project_id: project, event_ids: ids, templates: [], fields: [], entities: [] }
  let empty_visibility = EventVisibilitySnapshot { project_id: project, pending: [], published: [], dirty: [] }
  let window = QueryWindow { from_ns: scope.cutoff_ns - 2_592_000_000_000_000, until_ns: scope.cutoff_ns }
  let base = LogicalSqlScope { catalog: empty_catalog, events: inventory, window: window,
    visibility: empty_visibility, journal: journal }
  let names = Result.map_err(view_names(base), fn _ -> invalid_sql() end)?
  let model_ast = explain(reader, project, model.sql, [], deadline_ns, true)?
  let referenced = Result.map_err(referenced_views(model_ast, model, Set.from_list(List.map(names, fn view -> view.name end))),
    fn _ -> invalid_sql() end)?
  if !clock_free(model_ast) || Set.size(referenced) > 20 do
    return Err(invalid_sql())
  end

  let selected = for view in names when Set.contains(referenced, view.name) do
    view.event
  end
  let events = List.flat_map(selected, fn event ->
    case event do
      Some(value) -> [value]
      None -> []
    end
  end)
  let (resolved, named) = if List.length(events) == 0 do
    (base, names)
  else
    let event_ids = List.map(events, fn event -> event.id end)
    let (fields, visibility) = Result.map_err(catalog_details(pool, scope, basis, event_ids), query_scope_denied)?
    if List.length(fields) > 32 do
      return Err(invalid_sql())
    end
    let refs = CatalogRequest { events: event_ids, templates: [],
      fields: List.map(fields, fn row -> Map.get(row, "id") end), entities: [] }
    let catalog = Result.map_err(read_query_catalog(pool, scope.org_id, project, refs), fn _ -> invalid_sql() end)?
    let named_events = for event in inventory do
      let columns = for row in fields when Map.get(row, "event_type_id") == event.id do
        LogicalFieldName { id: Map.get(row, "id"), name: Map.get(row, "name") }
      end
      %{event | fields: columns}
    end
    let logical = %{base | catalog: %{catalog | event_ids: ids}, events: named_events, visibility: visibility}
    (logical, Result.map_err(view_names(logical), fn _ -> invalid_sql() end)?)
  end

  let prelude = Result.map_err(compile_prelude(resolved, named, referenced), fn _ -> invalid_sql() end)?
  let assembled = if prelude.sql == "" do
    model.sql
  else if List.length(model.ctes) == 0 do
    "WITH " <> prelude.sql <> "\n" <> model.sql
  else
    "WITH " <> prelude.sql <> ",\n" <> String.slice(model.sql, 4, String.length(model.sql))
  end
  if Bytes.length(Bytes.from_utf8(assembled)) + 12 > 196_608 do
    return Err(invalid_sql())
  end
  let ast = explain(reader, project, assembled, prelude.parameters, deadline_ns, false)?
  let _ = Result.map_err(check_assembled(ast, model_ast, prelude.tables, List.length(model.ctes) != 0),
    fn _ -> invalid_sql() end)?
  Ok(ScopedQuery { statement: ScopedRelation { project_id: project, sql: assembled, parameters: prelude.parameters },
    from_ns: window.from_ns, bucket: None })
end
