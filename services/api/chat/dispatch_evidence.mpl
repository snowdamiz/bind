from ChatResultStore import (
  ResultCall,
  lookup_preview_draft,
  publish_preview_draft,
  publish_query_result,
  read_model_result,
  read_web_result
)
from DashboardValidation import DashboardCompiledQuery
from PreviewItem import PreviewDraft
from QueryExecution import QueryScope
from QueryProjection import (
  RunQueryOutput,
  run_query_columns_json,
  run_query_model_json,
  run_query_rows_json
)
from RecordJson import JsonValue, encode_json_value, parse_json_value
from ResultAuthority import ResultBasis, result_thread
from ResultWire import PreviewDraftInput, QueryResultInput

pub fn save_dispatched_query(pool :: PoolHandle,
  entry :: ResultCall,
  raw_arguments :: String,
  result :: RunQueryOutput,
  expires :: Option<Int>) -> String!String do
  if entry.turn.basis.registry_epoch != result.registry_epoch do
    return Err("result_authority_changed")
  end
  let web = result.web
  let model = Option.map(result.model, run_query_model_json)
  let input = QueryResultInput {
    result_id: web.result_id,
    deletion_epoch: result.deletion_epoch,
    query_json: raw_arguments,
    from_ns: result.from_ns,
    until_ns: result.until_ns,
    compiled_sql: web.compiled_sql,
    columns_json: run_query_columns_json(web.columns),
    rows_json: run_query_rows_json(web.rows),
    row_count: web.row_count,
    duration_ms: web.duration_ms,
    model_json: model,
    source_expires_ns: expires
  }
  publish_query_result(pool, entry, input)?
  Ok(Option.unwrap_or(model, "{\"status\":\"model_projection_unavailable\"}"))
end

pub fn replay_dispatched_query(pool :: PoolHandle, entry :: ResultCall) -> String!String do
  let thread = result_thread(entry.turn.scope)
  let _ = Option.ok_or(read_web_result(pool, thread, entry.result_id)?, "result_expired")?
  case read_model_result(pool, thread, entry.result_id)? do
    Some(model) -> Ok(model.model_json)
    None -> Ok("{\"status\":\"model_projection_unavailable\"}")
  end
end

pub fn save_dispatched_preview(pool :: PoolHandle,
  entry :: ResultCall,
  draft :: PreviewDraft,
  expires :: Option<Int>) -> Unit!String do
  let results = for result in draft.results do
    let plan :: DashboardCompiledQuery = result.plan
    JsonObject([
      ("binding", JsonString(result.binding)),
      ("rows", JsonArray(result.rows)),
      ("compiled_sql", JsonString(plan.sql)),
      ("duration_ms", JsonNumber("#{result.duration_ms}"))
    ])
  end
  let item_json = encode_json_value(draft.item)?
  let results_json = encode_json_value(JsonArray(results))?
  let authority :: QueryScope = draft.authority
  let input = PreviewDraftInput {
    scope: draft.scope,
    basis: ResultBasis {
      registry_epoch: authority.registry_snapshot,
      deletion_epoch: authority.deletion_epoch
    },
    item_json: item_json,
    results_json: results_json,
    fits_dashboard_limits: draft.fits_dashboard_limits,
    source_expires_ns: expires
  }
  publish_preview_draft(pool, entry, input)
end

pub fn replay_dispatched_preview(pool :: PoolHandle,
  entry :: ResultCall) -> (JsonValue, Bool)!String do
  let thread = result_thread(entry.turn.scope)
  let id = Option.ok_or(entry.preview_id, "result_invalid")?
  let draft = Option.ok_or(lookup_preview_draft(pool,
      entry.turn,
      id,
      entry.turn.basis.deletion_epoch)?,
    "result_expired")?
  let web = Option.ok_or(read_web_result(pool, thread, entry.result_id)?, "result_expired")?
  let metadata = Json.parse(web.web_json)?
  let fits = Json.as_bool(Json.object_get(metadata, "fits_dashboard_limits")?)?
  let item = parse_json_value(draft.item_spec)?
  Ok((item, fits))
end
