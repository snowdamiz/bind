from Chat.DispatchEvidence import (
  replay_dispatched_preview,
  replay_dispatched_query,
  save_dispatched_preview,
  save_dispatched_query
)
from ChatCreateAlert import (
  AlertPreviewReaders,
  PendingChatAlert,
  create_alert_model_output,
  prepare_create_alert
)
from ChatExplainItem import run_explain_item
from ChatReadBudget import ChatReadBudget, charge_chat_reads, fresh_chat_read_budget
from ChatResultStore import (
  ResultCall, ResultKind, StoredResultSource, lookup_preview_draft, read_result_source, reserve_result_call
)
from ChatToolContract import ChatToolCall, ChatToolKind, decode_chat_tool_call
from ChatToolScope import ChatToolScope
from ChatUpdateItem import UpdateItemDraft, UpdateItemRequest, prepare_update_item_with_reader
from CodeSearch import code_search_model_data, run_search_code
from DashboardLiveValidation import dashboard_save_dependencies, execute_live_query
from DashboardValidation import (
  DashboardCompiledQuery,
  DashboardExecution,
  DashboardQueryLimits,
  DashboardValidation
)
from DeletionJournal import DeletionDecision
from GetDashboard import get_dashboard
from GetSchema import run_get_schema_for_answer
from Logs import ClickHouseLogReader
from PreviewItem import PreviewDraft, PreviewTurnBudget, preview_item, preview_item_model_payload
from QueryBudget import RunQueryBudget, reserve_run_query
from QueryExecution import QueryExecutor, QueryScope
from QueryProjection import RunQueryOutput
from RecordJson import JsonValue, encode_json_value
from ResultAuthority import ResultTurn, lock_turn, result_error
from RunQuery import run_query
from SaveItem import SaveItemDependencies, SaveItemDraft, SaveItemPreview, prepare_save_item
from SearchLogs import SearchLogsConfig, SearchLogsLease, search_logs_before

pub struct ChatTurnBudget do
  reads :: ChatReadBudget
  model_calls_left :: Int
  tools_left :: Int
  repairs_left :: Int
  query_validation_failures :: Int
  strong_tier :: Bool
end

## At most two trusted reads, for current value and historical replay. The
## provider uses those ceilings and the supplied absolute monotonic deadline.
pub struct ChatAlertPreviewPlan do
  scan_ceilings :: List<Int>
  before :: Fun(Int) -> AlertPreviewReaders
end

pub struct ChatDispatchConfig do
  pool :: PoolHandle
  chat_executor :: Option<QueryExecutor>
  dashboard_executor :: Option<QueryExecutor>
  search_logs :: Option<SearchLogsConfig>
  alert_preview :: Option<ChatAlertPreviewPlan>
  expected_dashboard_head :: Option<Int>
  source_expiry :: Fun(ChatToolScope, Int) -> Option<Int>!String
end

pub type ChatDispatchArtifact do
  NoDispatchArtifact
  DispatchedQuery(String)
  DispatchedPreview(String, String, JsonValue)
  DispatchedLogs(String)
  DispatchedSave(SaveItemDraft)
  DispatchedUpdate(UpdateItemDraft)
  DispatchedAlert(PendingChatAlert)
end

pub type ChatSourceLifetime do
  NoTransientSource
  CheckedSourceExpiry(Int)
  UnknownSourceExpiry
end

pub struct ChatDispatchReceipt do
  budget :: ChatTurnBudget
  # Send only as untrusted tool data through the model guard.
  model_json :: String
  artifact :: ChatDispatchArtifact
  source_lifetime :: ChatSourceLifetime
end

pub fn start_chat_turn_budget(strong :: Bool) -> ChatTurnBudget do
  let reads = fresh_chat_read_budget(Monotonic.now_nanos() + 90_000_000_000)
  ChatTurnBudget {
    reads: reads,
    model_calls_left: 8,
    tools_left: 10,
    repairs_left: 3,
    query_validation_failures: 0,
    strong_tier: strong
  }
end

pub fn reserve_chat_model_call(budget :: ChatTurnBudget) -> ChatTurnBudget!String do
  let _ = charge_chat_reads(budget.reads, 0, 0)?
  if budget.model_calls_left < 1 || budget.model_calls_left > 8 do
    return Err("chat_model_budget")
  end
  Ok(%{budget | model_calls_left: budget.model_calls_left - 1})
end

fn reply(budget :: ChatTurnBudget,
  model_json :: String,
  artifact :: ChatDispatchArtifact) -> ChatDispatchReceipt do
  ChatDispatchReceipt { budget: budget, model_json: model_json, artifact: artifact,
    source_lifetime: NoTransientSource }
end

fn with_source(receipt :: ChatDispatchReceipt, lifetime :: ChatSourceLifetime) -> ChatDispatchReceipt do
  %{receipt | source_lifetime: lifetime}
end

fn checked_expiry(expires :: Option<Int>) -> ChatSourceLifetime do
  case expires do
    Some(ns) when ns > 0 -> CheckedSourceExpiry(ns)
    _ -> UnknownSourceExpiry
  end
end

fn failed(budget :: ChatTurnBudget, code :: String) -> ChatDispatchReceipt do
  reply(budget, Json.encode(json { error: code }), NoDispatchArtifact)
end

fn draft_error(code :: String, tool :: String) -> String do
  if String.starts_with(code, tool <> "_") && Regex.is_match(~r/\A[a-z_]{1,60}\z/, code) do
    code
  else
    tool <> "_unavailable"
  end
end

fn repair_after(budget :: ChatTurnBudget, validation :: Bool) -> ChatTurnBudget do
  let failures = budget.query_validation_failures
    + if validation do
      1
    else
      0
    end
  %{budget |
    repairs_left: budget.repairs_left - 1,
    query_validation_failures: failures,
    strong_tier: budget.strong_tier || failures >= 2
  }
end

fn replay_source(config :: ChatDispatchConfig, entry :: ResultCall) -> ChatSourceLifetime do
  case read_result_source(config.pool, entry) do
    Ok(Some(source)) when !source.query_backed -> NoTransientSource
    Ok(Some(source)) when source.source_limited_expires_ns > 0 ->
      CheckedSourceExpiry(source.source_limited_expires_ns)
    Ok(Some(source)) when !Option.is_some(entry.preview_id) ->
      case config.source_expiry(entry.turn.scope, source.query_from_ns) do
        Ok(expiry) -> checked_expiry(expiry)
        Err(_) -> UnknownSourceExpiry
      end
    _ -> UnknownSourceExpiry
  end
end

fn query_dispatch(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  invocation :: ChatToolCall,
  entry :: ResultCall,
  raw :: String) -> ChatDispatchReceipt do
  let pool = config.pool
  if entry.published do
    case replay_dispatched_query(pool, entry) do
      Ok(model) ->
        return with_source(reply(budget, model, DispatchedQuery(entry.result_id)), replay_source(config, entry))
      Err(code) -> return failed(budget, result_error(code))
    end
  end
  let executor = case config.chat_executor do
    Some(executor) -> executor
    None -> return failed(budget, "query_unavailable")
  end
  let read = budget.reads
  let allowance = RunQueryBudget {
    queries_left: read.queries_left,
    scan_rows_left: read.rows_left,
    deadline_ns: read.deadline_ns
  }
  let (unspent, reservation) = case reserve_run_query(turn.scope, allowance) do
    Ok(value) -> value
    Err(error) -> return failed(budget, error.code)
  end
  let reads = %{read | queries_left: unspent.queries_left, rows_left: unspent.scan_rows_left}
  let charged = %{budget | reads: reads}
  case run_query(pool, executor, reservation, invocation, entry.result_id) do
    Ok(result) ->
      let result :: RunQueryOutput = result
      let remaining = %{charged |
        reads: %{reads | rows_left: reads.rows_left + result.unused_scan_rows}
      }
      let expiry = case config.source_expiry(turn.scope, result.from_ns) do
        Ok(expiry) -> expiry
        Err(code) -> return failed(remaining, result_error(code))
      end
      case save_dispatched_query(pool, entry, raw, result, expiry) do
        Ok(model) -> with_source(reply(remaining, model, DispatchedQuery(entry.result_id)), checked_expiry(expiry))
        Err(code) -> failed(remaining, result_error(code))
      end
    Err(error) ->
      let remaining = if error.code == "invalid_query" do
        repair_after(budget, true)
      else
        charged
      end
      let receipt = reply(remaining,
        Json.encode(json { error: error.code, path: error.path, message: error.message }),
        NoDispatchArtifact)
      if error.code == "query_result_limit" do with_source(receipt, UnknownSourceExpiry) else receipt end
  end
end

fn preview_ready(budget :: ChatTurnBudget,
  entry :: ResultCall,
  item :: JsonValue,
  fits :: Bool,
  lifetime :: ChatSourceLifetime) -> ChatDispatchReceipt do
  let preview_id = Option.unwrap_or(entry.preview_id, "")
  let model = Json.encode(json {
    code: "preview_valid",
    preview_id: preview_id,
    result_id: entry.result_id,
    fits_dashboard_limits: fits
  })
  with_source(reply(budget, model, DispatchedPreview(entry.result_id, preview_id, item)), lifetime)
end

fn preview_source_expiry(config :: ChatDispatchConfig, draft :: PreviewDraft) -> Option<Int>!String do
  let deadlines = for result in draft.results do
    case result.plan.oldest_event_read_ns do
      Some(from_ns) ->
        case config.source_expiry(draft.scope, from_ns)? do
          Some(deadline) -> deadline
          None -> return Ok(None)
        end
      None -> return Ok(None)
    end
  end
  case deadlines do
    [] -> Ok(None)
    first :: rest -> Ok(Some(List.reduce(rest, first, Math.min)))
  end
end

fn preview_dispatch(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  invocation :: ChatToolCall,
  entry :: ResultCall) -> ChatDispatchReceipt do
  let pool = config.pool
  if entry.published do
    case replay_dispatched_preview(pool, entry) do
      Ok((item, fits)) -> return preview_ready(budget, entry, item, fits, replay_source(config, entry))
      Err(code) -> return failed(budget, result_error(code))
    end
  end
  let executor = case config.chat_executor do
    Some(executor) -> executor
    None -> return failed(budget, "preview_unavailable")
  end
  let reads = budget.reads
  let allowance = PreviewTurnBudget {
    queries_left: reads.queries_left,
    rows_left: reads.rows_left,
    deadline_ns: reads.deadline_ns
  }
  let attempt = preview_item(pool, executor, invocation, turn.scope, allowance)
  let remaining = %{budget |
    reads: %{reads | queries_left: attempt.budget.queries_left, rows_left: attempt.budget.rows_left}
  }
  case attempt.outcome do
    Ok(draft) ->
      let expiry = case preview_source_expiry(config, draft) do
        Ok(expiry) -> expiry
        Err(code) -> return failed(remaining, result_error(code))
      end
      let lifetime = if draft.results == [] do NoTransientSource else checked_expiry(expiry) end
      case save_dispatched_preview(pool, entry, draft, expiry) do
        Ok(_) -> preview_ready(remaining, entry, draft.item, draft.fits_dashboard_limits, lifetime)
        Err(code) -> failed(remaining, result_error(code))
      end
    Err(error) ->
      let validation = List.contains(["shape", "references", "compilation"], error.check)
      let charged = if error.counts_as_repair do
        repair_after(remaining, validation)
      else
        remaining
      end
      let receipt = reply(charged, Json.encode(preview_item_model_payload(attempt)), NoDispatchArtifact)
      if error.check == "health" do with_source(receipt, UnknownSourceExpiry) else receipt end
  end
end

fn start_validation_reads(reads :: ChatReadBudget) -> Channel<ChatReadBudget>!String do
  let meter = Channel.bounded(1, :reject_newest)?
  Channel.try_send(meter, reads)?
  Ok(meter)
end

fn metered_dashboard_read(executor :: Option<QueryExecutor>,
  meter :: Channel<ChatReadBudget>,
  query_scope :: QueryScope,
  plan :: DashboardCompiledQuery,
  limits :: DashboardQueryLimits) -> DashboardExecution!String do
  let reader = Option.ok_or(executor, "dashboard reader unavailable")?
  let cold_ok = case reader.cold_reader do
    None -> true
    Some(cold) -> cold.user == "bind_dash_long"
  end
  let hot :: ClickHouseLogReader = reader.hot_reader
  if hot.user != "bind_dash" || !cold_ok do
    return Err("dashboard reader unavailable")
  end
  let before = Channel.recv(meter, 0)?
  let charged = case charge_chat_reads(before, 1, limits.max_rows_read) do
    Ok(budget) -> budget
    Err(code) ->
      Channel.try_send(meter, before)?
      return Err(code)
  end
  let outcome = execute_live_query(reader, query_scope, plan, limits, Some(charged.deadline_ns))
  let remaining = case outcome do
    Ok(result) when result.rows_read >= 0 && result.rows_read <= limits.max_rows_read ->
      %{charged | rows_left: charged.rows_left + limits.max_rows_read - result.rows_read}
    _ -> charged
  end
  Channel.try_send(meter, remaining)?
  outcome
end

fn save_dispatch(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  invocation :: ChatToolCall,
  index :: Int) -> ChatDispatchReceipt do
  let meter = case start_validation_reads(budget.reads) do
    Ok(meter) -> meter
    Err(_) -> return failed(budget, "save_item_unavailable")
  end
  let pool = config.pool
  let executor = config.dashboard_executor
  let deps = SaveItemDependencies {
    lookup_preview: fn(_scope :: ChatToolScope, id :: String, deletion :: DeletionDecision) do
      let stored = lookup_preview_draft(pool, turn, id, deletion.epoch)?
      Ok(Option.map(stored,
        fn preview -> SaveItemPreview {
          id: preview.id,
          scope: preview.scope,
          deletion_epoch: preview.basis.deletion_epoch,
          item_spec: preview.item_spec
        } end))
    end,
    validation: fn(scope :: ChatToolScope, deletion :: DeletionDecision, registry :: Int) do
      let basis = QueryScope {
        project_id: scope.project_id,
        registry_snapshot: registry,
        deletion_epoch: deletion.epoch
      }
      let validation = dashboard_save_dependencies(pool,
        scope.org_id,
        deletion.journal,
        basis,
        executor)
      DashboardValidation {
        load_registry: validation.load_registry,
        compile: validation.compile,
        execute: fn(plan :: DashboardCompiledQuery,
          limits :: DashboardQueryLimits) -> metered_dashboard_read(executor,
          meter,
          basis,
          plan,
          limits) end
      }
    end
  }
  let outcome = prepare_save_item(pool, invocation, turn.scope, index, deps)
  case Channel.recv(meter, 0) do
    Err(_) -> failed(%{budget | reads: %{budget.reads | queries_left: 0, rows_left: 0}},
      "save_item_unavailable")
    Ok(reads) ->
      let remaining = %{budget | reads: reads}
      let receipt = case outcome do
        Ok(draft) -> reply(remaining,
          "{\"status\":\"pending_confirmation\"}",
          DispatchedSave(draft))
        Err(code) -> failed(remaining, draft_error(code, "save_item"))
      end
      if reads.queries_left < budget.reads.queries_left do
        with_source(receipt, UnknownSourceExpiry)
      else
        receipt
      end
  end
end

fn update_dispatch(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  invocation :: ChatToolCall,
  index :: Int) -> ChatDispatchReceipt do
  let head = case config.expected_dashboard_head do
    Some(head) -> head
    None -> return failed(budget, "update_item_not_found")
  end
  let meter = case start_validation_reads(budget.reads) do
    Ok(meter) -> meter
    Err(_) -> return failed(budget, "update_item_unavailable")
  end
  let executor = config.dashboard_executor
  let request = UpdateItemRequest {
    expected_head: head,
    call_index: index,
    query_slots: budget.reads.queries_left,
    deadline_ns: budget.reads.deadline_ns
  }
  let read = fn(scope :: QueryScope,
    plan :: DashboardCompiledQuery,
    limits :: DashboardQueryLimits) -> metered_dashboard_read(executor,
    meter,
    scope,
    plan,
    limits) end
  let outcome = prepare_update_item_with_reader(config.pool, turn.scope, invocation, request, read)
  case Channel.recv(meter, 0) do
    Err(_) -> failed(%{budget | reads: %{budget.reads | queries_left: 0, rows_left: 0}},
      "update_item_unavailable")
    Ok(reads) ->
      let remaining = %{budget | reads: reads}
      let receipt = case outcome do
        Ok(draft) -> reply(remaining,
          "{\"status\":\"pending_confirmation\"}",
          DispatchedUpdate(draft))
        Err(code) -> failed(remaining, draft_error(code, "update_item"))
      end
      if reads.queries_left < budget.reads.queries_left do
        with_source(receipt, UnknownSourceExpiry)
      else
        receipt
      end
  end
end

fn alert_dispatch(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  invocation :: ChatToolCall,
  index :: Int) -> ChatDispatchReceipt do
  let plan = case config.alert_preview do
    Some(plan) -> plan
    None -> return failed(budget, "alert_preview_unavailable")
  end
  let caps = plan.scan_ceilings
  if List.length(caps) > 2 || List.any(caps, fn rows -> rows < 1 || rows > 1_000_000_000 end) do
    return failed(budget, "alert_preview_unavailable")
  end
  let remaining = case charge_chat_reads(budget.reads,
    List.length(caps),
    List.reduce(caps, 0, fn total, rows -> total + rows end)) do
    Ok(reads) -> %{budget | reads: reads}
    Err(code) -> return failed(budget, code)
  end
  let outcome = prepare_create_alert(config.pool,
    invocation,
    turn.scope,
    index,
    plan.before(remaining.reads.deadline_ns))
  let model = Json.encode(create_alert_model_output(outcome))
  case outcome do
    Ok(draft) -> with_source(reply(remaining, model, DispatchedAlert(draft)), UnknownSourceExpiry)
    Err(_) -> reply(remaining, model, NoDispatchArtifact)
  end
end

fn read_reply(budget :: ChatTurnBudget,
  result :: String!String,
  error :: String,
  lifetime :: ChatSourceLifetime) -> ChatDispatchReceipt do
  case result do
    Ok(model) -> with_source(reply(budget, model, NoDispatchArtifact), lifetime)
    Err(_) -> failed(budget, error)
  end
end

fn route_tool(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  invocation :: ChatToolCall,
  raw :: String,
  index :: Int) -> ChatDispatchReceipt do
  let pool = config.pool
  let scope = turn.scope
  case invocation.tool do
    ChatToolKind.RunQuery | ChatToolKind.PreviewItem ->
      if budget.repairs_left <= 0 do
        return failed(budget, "chat_repair_budget")
      end
      let is_query = invocation.tool == ChatToolKind.RunQuery
      let kind = if is_query do
        ResultKind.QueryResult
      else
        ResultKind.PreviewResult
      end
      case reserve_result_call(pool, turn, index, kind, raw) do
        Ok(entry) ->
          if is_query do
            query_dispatch(config, turn, budget, invocation, entry, raw)
          else
            preview_dispatch(config, turn, budget, invocation, entry)
          end
        Err(code) -> failed(budget, result_error(code))
      end
    ChatToolKind.SearchLogs ->
      case config.search_logs do
        None -> failed(budget, "search_logs_unavailable")
        Some(logs) ->
          let attempt = search_logs_before(pool, logs, scope, invocation, budget.reads)
          let remaining = %{budget | reads: attempt.budget}
          case attempt.outcome do
            Ok(result) ->
              let lifetime = case result.lease do
                SearchLogsLease.NoLogContributions -> NoTransientSource
                SearchLogsLease.LogSourceExpiry(ns) -> CheckedSourceExpiry(ns)
              end
              with_source(reply(remaining, result.model_json, DispatchedLogs(result.web_json)), lifetime)
            Err(code) -> failed(remaining, code)
          end
      end
    ChatToolKind.GetSchema -> read_reply(budget,
      run_get_schema_for_answer(pool, scope, invocation, turn.basis.registry_epoch, turn.basis.deletion_epoch),
      "schema_unavailable", NoTransientSource)
    ChatToolKind.GetDashboard ->
      let dashboard = Result.and_then(get_dashboard(pool, scope, invocation), encode_json_value)
      read_reply(budget, dashboard, "dashboard_read_unavailable", NoTransientSource)
    ChatToolKind.SearchCode ->
      let hits = Result.map(run_search_code(pool, scope, invocation),
        fn value -> Json.encode(code_search_model_data(value)) end)
      read_reply(budget, hits, "code_search_unavailable", UnknownSourceExpiry)
    ChatToolKind.ExplainItem -> read_reply(budget,
      run_explain_item(pool, scope, invocation),
      "explain_item_unavailable", UnknownSourceExpiry)
    ChatToolKind.SaveItem -> save_dispatch(config, turn, budget, invocation, index)
    ChatToolKind.UpdateItem -> update_dispatch(config, turn, budget, invocation, index)
    ChatToolKind.CreateAlert -> alert_dispatch(config, turn, budget, invocation, index)
  end
end

fn turn_authorized(pool :: PoolHandle, turn :: ResultTurn) -> Bool do
  case Repo.transaction(pool, fn(conn :: borrow PgConn) -> lock_turn(conn, turn) end) do
    Ok(_) -> true
    Err(_) -> false
  end
end

## The turn owner serializes calls and carries forward the returned budget.
## A received tool request can produce a draft, never publish an action.
pub fn dispatch_chat_tool(config :: ChatDispatchConfig,
  turn :: ResultTurn,
  budget :: ChatTurnBudget,
  name :: String,
  raw :: String) -> ChatDispatchReceipt do
  if Monotonic.now_nanos() >= budget.reads.deadline_ns do
    return failed(budget, "chat_turn_deadline")
  end
  if budget.tools_left < 1 || budget.tools_left > 10 do
    return failed(budget, "chat_tool_budget")
  end
  let accepted = %{budget | tools_left: budget.tools_left - 1}
  let invocation = case decode_chat_tool_call(name, raw) do
    Ok(invocation) -> invocation
    Err(error) -> return reply(accepted,
      Json.encode(json { error: error.code, path: error.path }),
      NoDispatchArtifact)
  end
  if !turn_authorized(config.pool, turn) do
    return failed(accepted, "chat_scope_denied")
  end
  let result = route_tool(config, turn, accepted, invocation, raw, 10 - budget.tools_left)
  if Monotonic.now_nanos() >= result.budget.reads.deadline_ns do
    return failed(result.budget, "chat_turn_deadline")
  end
  if !turn_authorized(config.pool, turn) do
    return failed(result.budget, "chat_scope_denied")
  end
  if Monotonic.now_nanos() >= result.budget.reads.deadline_ns do
    return failed(result.budget, "chat_turn_deadline")
  end
  result
end
