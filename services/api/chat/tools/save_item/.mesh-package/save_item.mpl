from ChatToolContract import ChatToolCall, ChatToolKind
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from DashboardValidation import (
  DashboardRefreshBudget, DashboardValidation, DashboardValidationScope, validate_dashboard_snapshot
)
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from RecordJson import JsonValue
from SaveItemSnapshot import SaveItemTarget, place_save_item

pub struct SaveItemPreview do
  id :: String
  scope :: ChatToolScope
  deletion_epoch :: Int
  item_spec :: String
end

pub struct SaveItemDependencies do
  lookup_preview :: Fun(ChatToolScope, String, DeletionDecision) -> Option<SaveItemPreview>!String
  validation :: Fun(ChatToolScope, DeletionDecision, Int) -> DashboardValidation
end

pub struct SaveItemReplayKey do
  turn_id :: String
  call_index :: Int
end

pub struct SaveItemDraft do
  scope :: ChatToolScope
  replay :: SaveItemReplayKey
  preview_id :: String
  page_id :: String
  section_id :: String
  item_id :: String
  expected_head :: Option<Int>
  deletion_epoch :: Int
  registry_epoch :: Int
  snapshot :: String
end

struct SaveItemBasis do
  expected_head :: Option<Int>
  deletion :: DeletionDecision
  registry_epoch :: Int
end

fn read_basis(conn :: borrow PgConn, scope :: ChatToolScope) -> SaveItemBasis!String do
  let visible = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "save_item_scope_denied" end)?
  let project = "#{scope.project_id}"
  let editors = Pg.query(conn,
    "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed",
    [project, scope.user_id])?
  case editors do
    [row] when Map.get(row, "allowed") == "t" -> ()
    _ -> return Err("save_item_edit_denied")
  end
  let rows = Pg.query(conn,
    """
    SELECT head.head_revision::text, basis.registry_epoch::text,
      journal.epoch::text, journal.decision, journal.rec_seqs::text
    FROM public.dashboard_save_basis($1::bigint) AS basis
    CROSS JOIN public.deletion_read_snapshot($1::bigint) AS journal
    LEFT JOIN public.dashboards AS head ON head.project_id = $1::bigint
    WHERE basis.deletion_epoch = journal.epoch AND journal.epoch = $2::bigint
      AND journal.decision = 'exclude_records'
    """,
    [project, "#{visible.deletion_epoch}"])?
  case rows do
    [row] ->
      let registry = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")), "save_item_unavailable")?
      let revision = case Map.get(row, "head_revision") do
        "" -> None
        value -> Some(Option.ok_or(String.to_int(value), "save_item_unavailable")?)
      end
      let deletion = decode_deletion_snapshot(rows, scope.project_id)?
      Ok(SaveItemBasis { expected_head: revision, registry_epoch: registry, deletion: deletion })
    _ -> Err("save_item_authority_changed")
  end
end

## Read the editable snapshot after the caller has established the scoped head.
pub fn read_chat_dashboard_snapshot(conn :: borrow PgConn, scope :: ChatToolScope,
  head :: Option<Int>) -> String!String do
  case head do
    None -> Ok("{\"spec_version\":1,\"pages\":[],\"items\":[]}")
    Some(revision) ->
      let rows = Pg.query(conn,
        """
        SELECT CASE WHEN octet_length(body) <= 1048576 THEN body END AS snapshot FROM (
          SELECT jsonb_set(revision.snapshot, '{items}', (
            SELECT coalesce(jsonb_agg(
              CASE WHEN jsonb_typeof(item.spec) = 'object' THEN item.spec - 'validation' ELSE item.spec END
              ORDER BY item.position), '[]'::jsonb)
            FROM jsonb_array_elements(revision.snapshot->'items') WITH ORDINALITY AS item(spec, position)
          ))::text AS body
          FROM public.dashboard_revisions AS revision
          WHERE (revision.project_id, revision.revision) = ($1::bigint, $2::bigint)
        ) AS editable
        """,
        ["#{scope.project_id}", "#{revision}"])?
      case rows do
        [row] ->
          let snapshot = Map.get(row, "snapshot")
          if snapshot == "" do Err("save_item_too_large") else Ok(snapshot) end
        _ -> Err("save_item_unavailable")
      end
  end
end

fn initial_read_error(reason :: String) -> String do
  case reason do
    "save_item_scope_denied" | "save_item_edit_denied" | "save_item_authority_changed" | "save_item_too_large" -> reason
    _ -> "save_item_unavailable"
  end
end

fn validation_error(reason :: String) -> String do
  case List.head(String.split(reason, " ")) do
    "dashboard_validation_shape" -> "save_item_invalid_shape"
    "dashboard_validation_references" -> "save_item_invalid_references"
    "dashboard_validation_compilation" -> "save_item_compilation_failed"
    "dashboard_validation_execution" -> "save_item_execution_failed"
    "dashboard_validation_health" -> "save_item_health_failed"
    "dashboard_validation_budget" -> "save_item_budget_failed"
    _ -> "save_item_unavailable"
  end
end

fn owns_preview(preview :: SaveItemPreview, id :: String, scope :: ChatToolScope,
  deletion :: DeletionDecision) -> Bool do
  let owner = preview.scope
  preview.id == id && owner.project_id == scope.project_id && owner.org_id == scope.org_id
    && owner.user_id == scope.user_id && owner.thread_id == scope.thread_id
    && owner.cutoff_ns > 0 && owner.cutoff_ns <= scope.cutoff_ns
    && preview.deletion_epoch == deletion.epoch
end

fn prepare_draft(scope :: ChatToolScope, preview_id :: String, target :: SaveItemTarget,
  replay :: SaveItemReplayKey, basis :: SaveItemBasis, current :: String,
  deps :: SaveItemDependencies) -> SaveItemDraft!String do
  let found = Result.map_err(deps.lookup_preview(scope, preview_id, basis.deletion),
    fn _ -> "save_item_unavailable" end)?
  let preview = case found do
    Some(preview) when owns_preview(preview, preview_id, scope, basis.deletion) -> preview
    _ -> return Err("save_item_preview_unavailable")
  end
  let suffix = Crypto.sha256_hex(Bytes.from_utf8("save_item:#{scope.project_id}:#{scope.thread_id}:#{replay.turn_id}:#{replay.call_index}"))
  let placement = place_save_item(current, preview.item_spec, target, suffix)?
  if Bytes.length(Bytes.from_utf8(placement.snapshot)) > 1048576 do
    return Err("save_item_too_large")
  end
  let validation = deps.validation(scope, basis.deletion, basis.registry_epoch)
  let snapshot = Result.map_err(validate_dashboard_snapshot(placement.snapshot, DashboardValidationScope {
    project_id: scope.project_id, now_ns: scope.cutoff_ns, agent: false,
    refresh: DashboardRefreshBudget { interval_ms: 30000, query_ms: 1000 }
  }, validation), validation_error)?
  if Bytes.length(Bytes.from_utf8(snapshot)) > 1048576 do
    return Err("save_item_too_large")
  end
  Ok(SaveItemDraft {
    scope: scope, replay: replay, preview_id: preview_id, page_id: placement.page_id,
    section_id: placement.section_id, item_id: placement.item_id, expected_head: basis.expected_head,
    deletion_epoch: basis.deletion.epoch, registry_epoch: basis.registry_epoch, snapshot: snapshot
  })
end

## The preview adapter returns its stored owner and evidence epoch. Validation
## readers use the supplied scope, cutoff, registry epoch and deletion journal.
pub fn prepare_save_item(pool :: PoolHandle, invocation :: ChatToolCall, scope :: ChatToolScope,
  call_index :: Int, deps :: SaveItemDependencies) -> SaveItemDraft!String do
  let arguments = invocation.arguments
  if invocation.tool != ChatToolKind.SaveItem || call_index < 0 || call_index >= 10
    || String.trim(scope.turn_id) == "" || Map.size(arguments) != 2 || !Map.has_key(arguments, "preview_id") do
    return Err("save_item_invalid_call")
  end
  let preview_id = case Map.get(arguments, "preview_id") do
    JsonString(id) -> id
    _ -> return Err("save_item_invalid_call")
  end
  let target = if Map.has_key(arguments, "page_id") do
    case Map.get(arguments, "page_id") do
      JsonString(page) -> SaveItemTarget.ExistingPage(page)
      _ -> return Err("save_item_invalid_call")
    end
  else
    if !Map.has_key(arguments, "new_page_title") do return Err("save_item_invalid_call") end
    case Map.get(arguments, "new_page_title") do
      JsonString(title) -> SaveItemTarget.NewPage(title)
      _ -> return Err("save_item_invalid_call")
    end
  end
  let replay = SaveItemReplayKey { turn_id: scope.turn_id, call_index: call_index }
  let initial = Repo.transaction(pool, fn (conn :: borrow PgConn) do
    let basis = read_basis(conn, scope)?
    let current = read_chat_dashboard_snapshot(conn, scope, basis.expected_head)?
    Ok((basis, current))
  end)
  let (basis, current) = Result.map_err(initial, initial_read_error)?
  let prepared = prepare_draft(scope, preview_id, target, replay, basis, current, deps)
  let final = Repo.transaction(pool, fn (conn :: borrow PgConn) do
    read_basis(conn, scope)
  end)
  case final do
    Ok(current) when current.deletion.epoch == basis.deletion.epoch
      && current.registry_epoch == basis.registry_epoch && current.expected_head == basis.expected_head ->
      prepared
    _ -> Err("save_item_authority_changed")
  end
end

pub fn save_item_model_result(result :: SaveItemDraft!String) -> Json do
  case result do
    Ok(_) -> json { status: "pending_confirmation" }
    Err(code) -> json { error: code }
  end
end
