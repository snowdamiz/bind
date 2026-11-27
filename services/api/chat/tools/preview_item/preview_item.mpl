from ChatToolContract import ChatToolCall, ChatToolKind
from ChatToolScope import ChatReadAuthority, ChatToolScope, authorize_chat_tool_read
from DashboardLiveValidation import compile_scoped_live_query, execute_live_chat_query
from DashboardReferences import (
  DashboardRegistry,
  check_item_references,
  check_query_references,
  dashboard_member,
  string
)
from DashboardRegistrySource import read_scoped_dashboard_registry
from DashboardShape import create_dashboard_shape_check
from DashboardValidation import (
  DashboardCompiledQuery,
  DashboardDataHealth,
  DashboardQueryLimits,
  dashboard_group_limit,
  dashboard_health_warnings,
  dashboard_query_limits
)
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from QueryExecution import (
  QueryExecutor,
  QueryScope,
  chat_query_result_rows,
  chat_query_rows_per_read
)
from RecordJson import JsonValue

pub struct PreviewTurnBudget do
  queries_left :: Int
  rows_left :: Int
  deadline_ns :: Int
end

pub struct PreviewItemStatus do
  code :: String
  check :: String
  message :: String
  counts_as_repair :: Bool
end

## Ledger input. Rows are for the web result card or a future redaction pass.
## The exact plan is server-only evidence for the inspection renderer.
pub struct PreviewQueryEvidence do
  binding :: String
  plan :: DashboardCompiledQuery
  rows :: List<JsonValue>
  duration_ms :: Int
end

pub struct PreviewDraft do
  scope :: ChatToolScope
  authority :: QueryScope
  item :: JsonValue
  results :: List<PreviewQueryEvidence>
  fits_dashboard_limits :: Bool
end

pub struct PreviewItemAttempt do
  outcome :: Result<PreviewDraft, PreviewItemStatus>
  budget :: PreviewTurnBudget
end

struct PreviewQuery do
  binding :: String
  ir :: JsonValue
end

struct PreparedPreview do
  authority :: QueryScope
  plans :: List<(String, DashboardCompiledQuery)>
end

fn failure(code :: String, check :: String, message :: String) -> PreviewItemStatus do
  PreviewItemStatus { code: code, check: check, message: message, counts_as_repair: check != "" }
end

fn status(code :: String) -> PreviewItemStatus do
  case code do
    "preview_shape" -> failure(code, "shape", "Supply a valid ItemSpec draft without an id.")
    "preview_references" -> failure(code,
      "references",
      "Use active references and link targets from this project.")
    "preview_compilation" -> failure(code,
      "compilation",
      "Use a supported query whose time window ends by the turn cutoff.")
    "preview_execution" -> failure(code,
      "execution",
      "The query could not finish within the chat limits. Narrow its time range or result size.")
    "preview_no_data" -> failure(code, "health", "The query returned no display data.")
    "preview_all_zero" -> failure(code, "health", "The query returned only zeros.")
    "preview_group_limit" -> failure(code,
      "health",
      "The query returned more groups than this primitive can display.")
    "chat_query_budget" -> failure(code,
      "",
      "The turn has insufficient query budget for this preview.")
    "chat_scope_denied" -> failure(code, "", "The thread's project is unavailable for preview.")
    "preview_authority_changed" -> failure(code,
      "",
      "Project data authority changed during preview. Try again.")
    _ -> failure("preview_unavailable", "", "The preview service is unavailable.")
  end
end

fn rejected(budget :: PreviewTurnBudget, code :: String) -> PreviewItemAttempt do
  PreviewItemAttempt { outcome: Err(status(code)), budget: budget }
end

## Fixed metadata for the model. The caller assigns ledger IDs and passes
## tool messages through the normal redaction guard.
pub fn preview_item_model_payload(attempt :: PreviewItemAttempt) -> Json do
  case attempt.outcome do
    Ok(preview) -> json {
      code: "preview_valid",
      fits_dashboard_limits: preview.fits_dashboard_limits
    }
    Err(error) -> json { code: error.code, check: error.check, message: error.message }
  end
end

pub fn check_preview_item_shape(item :: JsonValue) -> Unit!String do
  let fields = case item do
    JsonObject(fields) -> fields
    _ -> return Err("preview_shape")
  end
  if List.any(fields, fn((key, _)) -> key == "id" end) do
    return Err("preview_shape")
  end
  let validate = Result.map_err(create_dashboard_shape_check(), fn _ -> "preview_unavailable" end)?
  # ItemSpec requires an ID. This sentinel exists only for the shape check.
  Result.map_err(validate([JsonObject([("id", JsonString("itm_PreviewShape"))] ++ fields)]),
    fn _ -> "preview_shape" end)
end

fn checked_item(invocation :: ChatToolCall) -> JsonValue!String do
  if invocation.tool != ChatToolKind.PreviewItem
    || Map.size(invocation.arguments) != 1
    || !Map.has_key(invocation.arguments, "item") do
    return Err("preview_shape")
  end
  let item = Map.get(invocation.arguments, "item")
  check_preview_item_shape(item)?
  Ok(item)
end

fn item_queries(item :: JsonValue) -> List<PreviewQuery> do
  case dashboard_member(item, "query") do
    JsonNull ->
      case dashboard_member(dashboard_member(item, "config"), "bindings") do
        JsonObject(bindings) ->
          for (name, binding) in bindings do
            PreviewQuery { binding: name, ir: dashboard_member(binding, "query") }
          end
        _ -> []
      end
    query -> [PreviewQuery { binding: "", ir: query }]
  end
end

fn linked_pages(conn :: borrow PgConn, project :: Int, item :: JsonValue) -> Set<String>!String do
  let item_link = dashboard_member(item, "link")
  let row_link = dashboard_member(dashboard_member(item, "config"), "row_link")
  let page = string(dashboard_member(item_link, "page"))
  let row_page = string(dashboard_member(row_link, "page"))
  if page == "" && row_page == "" do
    return Ok(Set.from_list([]))
  end
  let rows = Pg.query(conn,
    """
    SELECT page.spec->>'id' AS id
    FROM public.dashboards d
    JOIN public.dashboard_revisions r ON (r.project_id, r.revision) = (d.project_id, d.head_revision)
    CROSS JOIN LATERAL jsonb_array_elements(r.snapshot->'pages') AS page(spec)
    WHERE d.project_id = $1::bigint AND page.spec->>'id' IN ($2, $3)
    """,
    ["#{project}", page, row_page])?
  Ok(Set.from_list(List.map(rows, fn row -> Map.get(row, "id") end)))
end

fn read_authority(conn :: borrow PgConn, scope :: ChatToolScope) -> QueryScope!String do
  let auth :: ChatReadAuthority = Result.map_err(authorize_chat_tool_read(conn, scope),
    fn _ -> "chat_scope_denied" end)?
  let rows = Pg.query(conn,
    """
    SELECT registry_epoch::text FROM public.dashboard_save_basis($1::bigint)
    WHERE decision = 'exclude_records' AND deletion_epoch = $2::bigint
    """,
    ["#{scope.project_id}", "#{auth.deletion_epoch}"])?
  case rows do
    [row] ->
      let epoch = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")),
        "preview_unavailable")?
      Ok(QueryScope {
        project_id: scope.project_id,
        registry_snapshot: epoch,
        deletion_epoch: auth.deletion_epoch
      })
    _ -> Err("chat_scope_denied")
  end
end

fn prepare(pool :: PoolHandle,
  scope :: ChatToolScope,
  item :: JsonValue,
  queries :: List<PreviewQuery>) -> PreparedPreview!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
      let authority = read_authority(conn, scope)?
      let registry :: DashboardRegistry = read_scoped_dashboard_registry(conn, scope.project_id)?
      let pages = linked_pages(conn, scope.project_id, item)?
      let _ = Result.map_err(check_item_references(registry, item, pages),
        fn _ -> "preview_references" end)?
      for query in queries do
        Result.map_err(check_query_references(registry, query.ir),
          fn _ -> "preview_references" end)?
      end
      if List.length(queries) == 0 do
        return Ok(PreparedPreview { authority: authority, plans: [] })
      end
      let rows = Pg.query(conn,
        """
      SELECT epoch::text, decision, rec_seqs::text FROM public.deletion_read_snapshot($1::bigint)
      """,
        ["#{scope.project_id}"])?
      let deletion :: DeletionDecision = decode_deletion_snapshot(rows, scope.project_id)?
      if deletion.epoch != authority.deletion_epoch do
        return Err("preview_authority_changed")
      end
      let plans = for query in queries do
        let (plan, _) = Result.map_err(compile_scoped_live_query(conn,
            deletion.journal,
            query.ir,
            scope.cutoff_ns,
            true),
          fn _ -> "preview_compilation" end)?
        if plan.project_id != scope.project_id || plan.sql == "" do
          return Err("preview_compilation")
        end
        let entry = (query.binding, plan)
        entry
      end
      Ok(PreparedPreview { authority: authority, plans: plans })
    end)
end

fn still_authorized(pool :: PoolHandle, scope :: ChatToolScope, authority :: QueryScope) -> Bool do
  let current = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
      read_authority(conn, scope)
    end)
  case current do
    Ok(value) -> value.registry_snapshot == authority.registry_snapshot
      && value.deletion_epoch == authority.deletion_epoch
    Err(_) -> false
  end
end

fn can_query(budget :: PreviewTurnBudget) -> Bool do
  budget.queries_left > 0
    && budget.rows_left >= chat_query_rows_per_read()
    && Monotonic.now_nanos() < budget.deadline_ns
end

fn run_plans(pool :: PoolHandle,
  executor :: QueryExecutor,
  preview :: PreviewDraft,
  plans :: List<(String, DashboardCompiledQuery)>,
  budget :: PreviewTurnBudget) -> PreviewItemAttempt do
  case plans do
    [] ->
      if Monotonic.now_nanos() >= budget.deadline_ns do
        return rejected(budget, "chat_query_budget")
      end
      let result = %{preview | results: List.reverse(preview.results)}
      PreviewItemAttempt { outcome: Ok(result), budget: budget }
    (binding, plan) :: remaining ->
      if !can_query(budget) do
        return rejected(budget, "chat_query_budget")
      end
      let attempted = %{budget | queries_left: budget.queries_left - 1}
      let limits = DashboardQueryLimits {
        timeout_ms: 15_000,
        max_rows_read: chat_query_rows_per_read(),
        max_result_rows: chat_query_result_rows()
      }
      let execution = execute_live_chat_query(executor,
        preview.authority,
        plan,
        limits,
        budget.deadline_ns)
      let result = case execution do
        Ok(result) -> result
        Err(_) ->
          let charged = %{attempted | rows_left: attempted.rows_left - chat_query_rows_per_read()}
          return rejected(charged, "preview_execution")
      end
      let charged = %{attempted | rows_left: attempted.rows_left - result.rows_read}
      if !still_authorized(pool, preview.scope, preview.authority) do
        return rejected(charged, "preview_authority_changed")
      end
      let group_limit = dashboard_group_limit(preview.item)
      if List.length(dashboard_health_warnings(result, group_limit)) > 0 do
        let code = if List.length(result.rows) == 0
          || result.health == DashboardDataHealth.NoData do
          "preview_no_data"
        else if result.health == DashboardDataHealth.AllZero do
          "preview_all_zero"
        else
          "preview_group_limit"
        end
        return rejected(charged, code)
      end
      let now_ns = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
      let dashboard = dashboard_query_limits(plan, now_ns)
      let fits = preview.fits_dashboard_limits
        && result.duration_ms <= dashboard.timeout_ms
        && result.rows_read <= dashboard.max_rows_read
        && List.length(result.rows) <= dashboard.max_result_rows
      let entry = PreviewQueryEvidence {
        binding: binding,
        plan: plan,
        rows: result.rows,
        duration_ms: result.duration_ms
      }
      run_plans(pool,
        executor,
        %{preview | results: [entry] ++ preview.results, fits_dashboard_limits: fits},
        remaining,
        charged)
  end
end

## The turn coordinator serializes tool calls and carries forward the returned
## budget on success and failure. The deadline is in monotonic nanoseconds.
pub fn preview_item(pool :: PoolHandle,
  executor :: QueryExecutor,
  invocation :: ChatToolCall,
  scope :: ChatToolScope,
  budget :: PreviewTurnBudget) -> PreviewItemAttempt do
  let item = case checked_item(invocation) do
    Ok(item) -> item
    Err(code) -> return rejected(budget, code)
  end
  let queries = item_queries(item)
  if budget.queries_left < List.length(queries)
    || budget.queries_left > 6
    || budget.rows_left < 0
    || budget.rows_left > 3_000_000_000
    || Monotonic.now_nanos() >= budget.deadline_ns
    || (List.length(queries) > 0 && !can_query(budget)) do
    return rejected(budget, "chat_query_budget")
  end
  let prepared = case prepare(pool, scope, item, queries) do
    Ok(prepared) -> prepared
    Err(code) -> return rejected(budget, code)
  end
  if List.length(prepared.plans) > 0 && !still_authorized(pool, scope, prepared.authority) do
    return rejected(budget, "preview_authority_changed")
  end
  let draft = PreviewDraft {
    scope: scope,
    authority: prepared.authority,
    item: item,
    results: [],
    fits_dashboard_limits: true
  }
  run_plans(pool, executor, draft, prepared.plans, budget)
end
