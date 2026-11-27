from ChatToolContract import ChatToolCall, ChatToolKind
from ChatToolScope import ChatToolScope
from DashboardLiveValidation import compile_live_query, execute_live_query
from DashboardReferences import DashboardRegistry, dashboard_member
from DashboardRegistrySource import read_dashboard_registry
from DashboardValidation import (
  DashboardCompiledQuery,
  DashboardExecution,
  DashboardQueryLimits,
  DashboardRefreshBudget,
  DashboardValidation,
  DashboardValidationScope,
  validate_dashboard_snapshot
)
from PatchSnapshot import (
  find_item,
  id_of,
  page_items,
  put_member,
  read_layout,
  remove_member,
  replace_node,
  same_value,
  value_text
)
from QueryExecution import QueryExecutor, QueryScope
from RecordJson import JsonValue, encode_json_value, parse_json_value
from UpdateItemBasis import capture_update_item_basis, recheck_update_item_basis

pub type UpdateItemPath do
  Title
  Description
  QuerySpec
  Config
  Link
  Layout
end

pub struct UpdateItemChange do
  path :: UpdateItemPath
  before :: JsonValue
  proposed :: JsonValue
end

pub struct UpdateItemRequest do
  expected_head :: Int
  call_index :: Int
  query_slots :: Int
  deadline_ns :: Int
end

pub type UpdateItemReader = Fun(QueryScope, DashboardCompiledQuery, DashboardQueryLimits) -> DashboardExecution!String

## Server-side input for the confirmation coordinator. Keep it with this turn.
pub struct UpdateItemDraft do
  scope :: ChatToolScope
  expected_head :: Int
  registry_epoch :: Int
  deletion_epoch :: Int
  idempotency_key :: String
  page_id :: String
  item_id :: String
  replacement :: JsonValue
  changes :: List<UpdateItemChange>
  user_modified_added :: List<String>
end

fn editable_paths() -> List<(String, UpdateItemPath)> do
  [
    ("title", Title),
    ("description", Description),
    ("query", QuerySpec),
    ("config", Config),
    ("link", Link),
    ("layout", Layout)
  ]
end

fn path_name(path :: UpdateItemPath) -> String do
  case path do
    Title -> "title"
    Description -> "description"
    QuerySpec -> "query"
    Config -> "config"
    Link -> "link"
    Layout -> "layout"
  end
end

fn decode_patch(invocation :: ChatToolCall) -> (String, Map<String, JsonValue>)!String do
  if invocation.tool != ChatToolKind.UpdateItem
    || Map.size(invocation.arguments) != 2
    || !Map.has_key(invocation.arguments, "item_id")
    || !Map.has_key(invocation.arguments, "patch") do
    return Err("update_item_invalid_call")
  end
  case (Map.get(invocation.arguments, "item_id"), Map.get(invocation.arguments, "patch")) do
    (JsonString(id), JsonObject(entries)) when Regex.is_match(~r/\Aitm_[A-Za-z0-9]{4,64}\z/, id) ->
      let patch = Map.from_list(entries)
      let allowed = Set.from_list(List.map(editable_paths(), fn((key, _)) -> key end))
      if entries == []
        || Map.size(patch) != List.length(entries)
        || List.any(entries, fn((key, _)) -> !Set.contains(allowed, key) end) do
        return Err("update_item_invalid_patch")
      end
      Ok((id, patch))
    _ -> Err("update_item_invalid_call")
  end
end

fn item_changes(item :: JsonValue, patch :: Map<String, JsonValue>) -> List<UpdateItemChange> do
  List.flat_map(editable_paths(),
    fn((key, path)) do
      if !Map.has_key(patch, key) do
        return []
      end
      let before = dashboard_member(item, key)
      let proposed = Map.get(patch, key)
      if same_value(before, proposed) do
        []
      else
        [UpdateItemChange { path: path, before: before, proposed: proposed }]
      end
    end)
end

fn apply_changes(item :: JsonValue,
  changes :: List<UpdateItemChange>) -> (JsonValue, List<String>)!String do
  let ownership = dashboard_member(item, "ownership")
  let existing = case dashboard_member(ownership, "user_modified") do
    JsonArray(paths) -> paths
    _ -> return Err("update_item_validation_shape")
  end
  let paths = List.map(changes, fn change -> path_name(change.path) end)
  let added = List.filter(paths, fn key -> !List.contains(existing, JsonString(key)) end)
  let modified = existing ++ List.map(added, fn key -> JsonString(key) end)
  if List.length(modified) > 64 do
    return Err("update_item_ownership_limit")
  end
  let patched = List.reduce(changes,
    item,
    fn(current, change) do
      let key = path_name(change.path)
      case (change.path, change.proposed) do
        (Description, JsonNull) | (Link, JsonNull) -> remove_member(current, key)
        _ -> put_member(current, key, change.proposed)
      end
    end)
  let updated = put_member(ownership, "user_modified", JsonArray(modified))
  Ok((put_member(patched, "ownership", updated), added))
end

## Reapply the tool's editable fields to the exact head item. Comparing the
## result with the staged replacement also verifies the derived ownership.
pub fn rebuild_update_item(item :: JsonValue, stored :: JsonValue) -> JsonValue!String do
  let patch = Map.from_list(List.map(editable_paths(),
    fn((key, _)) -> (key, dashboard_member(stored, key)) end))
  let changes = item_changes(item, patch)
  if changes == [] do return Err("update_item_no_changes") end
  let (replacement, _) = apply_changes(item, changes)?
  if same_value(replacement, stored) do Ok(replacement) else Err("update_item_invalid_patch") end
end

fn encode(value :: JsonValue) -> String!String do
  Result.map_err(encode_json_value(value), fn _ -> "update_item_validation_shape" end)
end

## Send this projection through chat's redaction guard before model delivery.
pub fn update_item_model_result(draft :: UpdateItemDraft) -> String!String do
  let diff = for change in draft.changes do
    JsonObject([
      ("path", JsonString(path_name(change.path))),
      ("before", change.before),
      ("after", change.proposed)
    ])
  end
  let result = encode(JsonObject([
    ("status", JsonString("pending_confirmation")),
    ("item_id", JsonString(draft.item_id)),
    ("changes", JsonArray(diff))
  ]))?
  if Bytes.length(Bytes.from_utf8(result)) > 65_536 do
    return Err("update_item_diff_too_large")
  end
  Ok(result)
end

fn query_count(item :: JsonValue) -> Int do
  case dashboard_member(item, "query") do
    JsonNull ->
      case dashboard_member(dashboard_member(item, "config"), "bindings") do
        JsonObject(bindings) -> List.length(bindings)
        _ -> 0
      end
    _ -> 1
  end
end

fn validation_code(reason :: String) -> String do
  let codes = ["shape", "references", "compilation", "execution", "health", "budget"]
  case List.find(codes,
    fn stage -> String.starts_with(reason, "dashboard_validation_#{stage} ") end) do
    Some(stage) -> "update_item_validation_#{stage}"
    None -> "update_item_unavailable"
  end
end

## The dispatcher supplies the dashboard revision, zero-based call index,
## reserved query slots and monotonic turn deadline. The model supplies the patch.
pub fn prepare_update_item(pool :: PoolHandle,
  executor :: Option<QueryExecutor>,
  scope :: ChatToolScope,
  invocation :: ChatToolCall,
  request :: UpdateItemRequest) -> UpdateItemDraft!String do
  let read = fn(query_scope :: QueryScope,
    plan :: DashboardCompiledQuery,
    limits :: DashboardQueryLimits) do
    let reader = Option.ok_or(executor, "dashboard reader unavailable")?
    execute_live_query(reader, query_scope, plan, limits, Some(request.deadline_ns))
  end
  prepare_update_item_with_reader(pool, scope, invocation, request, read)
end

pub fn prepare_update_item_with_reader(pool :: PoolHandle,
  scope :: ChatToolScope,
  invocation :: ChatToolCall,
  request :: UpdateItemRequest,
  read :: UpdateItemReader) -> UpdateItemDraft!String do
  let (item_id, patch) = decode_patch(invocation)?
  if request.expected_head < 1
    || request.call_index < 0
    || request.call_index >= 10
    || request.query_slots < 0
    || request.query_slots > 6
    || scope.turn_id == "" do
    return Err("update_item_invalid_context")
  end
  if Monotonic.now_nanos() >= request.deadline_ns do
    return Err("update_item_deadline")
  end
  let basis = capture_update_item_basis(pool, scope, request.expected_head)?
  let snapshot = Result.map_err(parse_json_value(basis.snapshot),
    fn _ -> "update_item_validation_shape" end)?
  let dashboard = Result.map_err(read_layout(snapshot), fn _ -> "update_item_validation_shape" end)?
  let placement = Option.ok_or(find_item(dashboard, item_id), "update_item_not_found")?
  let changes = item_changes(placement.item, patch)
  if changes == [] do
    return Err("update_item_no_changes")
  end
  let (replacement, added) = apply_changes(placement.item, changes)?
  let page = placement.location.page
  let page_id = id_of(page)
  let candidate_items = replace_node(dashboard.items, replacement)
  let candidate = encode(put_member(snapshot, "items", JsonArray(candidate_items)))?
  if Bytes.length(Bytes.from_utf8(candidate)) > 1048576 do
    return Err("update_item_snapshot_too_large")
  end
  let draft = UpdateItemDraft {
    scope: scope,
    expected_head: request.expected_head,
    registry_epoch: basis.query_scope.registry_snapshot,
    deletion_epoch: basis.query_scope.deletion_epoch,
    idempotency_key: "#{scope.turn_id}:#{request.call_index}",
    page_id: page_id,
    item_id: item_id,
    replacement: replacement,
    changes: changes,
    user_modified_added: added
  }
  let _ = update_item_model_result(draft)?
  # Validate the whole edited page for its refresh budget, with the other page IDs for link resolution.
  let items = replace_node(page_items(dashboard, page), replacement)
  let count = List.reduce(items, 0, fn(total, item) -> total + query_count(item) end)
  if count > request.query_slots do
    return Err("update_item_query_limit")
  end
  let pages = for other in dashboard.pages do
    if id_of(other) == page_id do
      page
    else
      JsonObject([
        ("id", JsonString(id_of(other))),
        ("title", JsonString(value_text(other, "title"))),
        ("sections", JsonArray([]))
      ])
    end
  end
  let validation_input = encode(put_member(put_member(snapshot, "pages", JsonArray(pages)),
    "items",
    JsonArray(items)))?
  let recheck = fn -> recheck_update_item_basis(pool,
    scope,
    request.expected_head,
    basis.query_scope) end
  let deps = DashboardValidation {
    load_registry: fn project -> read_dashboard_registry(pool, scope.org_id, project) end,
    compile: fn(_registry :: DashboardRegistry, value :: JsonValue, cutoff :: Int) do
      let (plan, _) = compile_live_query(pool, scope.org_id, basis.journal, value, cutoff, true)?
      Ok(plan)
    end,
    execute: fn(plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits) do
      recheck()?
      read(basis.query_scope, plan, limits)
    end
  }
  let validated = validate_dashboard_snapshot(validation_input,
    DashboardValidationScope {
      project_id: scope.project_id,
      now_ns: scope.cutoff_ns,
      agent: false,
      refresh: DashboardRefreshBudget { interval_ms: 30000, query_ms: 1000 }
    },
    deps)
  recheck()?
  if Monotonic.now_nanos() >= request.deadline_ns do
    return Err("update_item_deadline")
  end
  let _ = Result.map_err(validated, validation_code)?
  Ok(draft)
end
