from ActionDraft import ActionDraft, EncodedDraft, decode_draft, encode_draft
from ChatToolScope import ChatToolScope
from ResultAuthority import (
  ResultBasis, ResultThread, ResultTurn, current_basis, durable_result_write, exact_uuid,
  load_turn, matching_basis, result_thread, thread_params
)
from Session import authenticate_session

pub struct ActionKey do
  thread :: ResultThread
  turn_id :: String
  action_id :: String
end

pub struct ActionStamp do
  action_id :: String
  draft_digest :: String
end

pub struct StagedAction do
  call_index :: Int
  action_id :: String
  kind :: String
  target_id :: String
end

pub struct PendingAction do
  stamp :: ActionStamp
  turn :: ResultTurn
  draft :: ActionDraft
end

pub type ActionOutcome do
  ItemSaved(String, Int)
  ItemUpdated(String, Int)
  AlertCreated(String, Int)
end

pub struct ActionReceipt do
  action_id :: String
  outcome :: ActionOutcome
end

pub fn action_outcome_fields(outcome :: ActionOutcome) -> (String, String, String) do
  case outcome do
    ItemSaved(target, version) -> ("save_item", target, "#{version}")
    ItemUpdated(target, version) -> ("update_item", target, "#{version}")
    AlertCreated(target, version) -> ("create_alert", target, "#{version}")
  end
end

pub struct ThreadActionReceipt do
  turn_id :: String
  receipt :: ActionReceipt
end

pub type ActionState do
  Pending(PendingAction)
  Applied(ActionReceipt)
  Rejected
  Expired
end

pub type ActionReview do
  PendingReview(String, String, String, List<String>)
  AppliedReview(ActionReceipt)
end

pub struct ChatDashboardPublication do
  snapshot :: String
  summary :: String
  changes :: String
end

pub type ActionPublication do
  PublishDashboard(ChatDashboardPublication)
  PublishAlert(String)
end

pub struct PreparedAction do
  expected :: ActionStamp
  publication :: ActionPublication
end

fn action_error(reason :: String) -> String do
  case reason do
    "action_scope_denied" | "action_authority_changed" | "action_base_changed" -> reason
    "action_invalid" | "action_call_conflict" | "action_preparation_changed" -> reason
    "action_rejected" | "action_expired" | "action_effect_failed" | "action_channel_changed" -> reason
    _ -> "action_store_unavailable"
  end
end

fn authorize(conn :: borrow PgConn, session_token :: String, thread :: ResultThread) -> ResultBasis!String do
  if thread.project_id < 1 || thread.project_id > 4294967295 || !exact_uuid(thread.org_id)
    || !exact_uuid(thread.user_id) || !exact_uuid(thread.thread_id) do
    return Err("action_scope_denied")
  end
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let session = Option.ok_or(authenticate_session(conn, session_token)?, "action_scope_denied")?
  if session.user_id != thread.user_id do return Err("action_scope_denied") end
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true), set_config('bind.user_id', $3, true)",
    [thread.org_id, "#{thread.project_id}", thread.user_id])?
  let rows = Pg.query(conn, "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed",
    ["#{thread.project_id}", thread.user_id])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> ()
    _ -> return Err("action_scope_denied")
  end
  let basis = current_basis(conn, thread.project_id)
  case basis do
    Err("result_scope_denied") | Err("result_authority_changed") -> Err("action_authority_changed")
    _ -> basis
  end
end

fn authorize_turn(conn :: borrow PgConn, thread :: ResultThread, turn_id :: String) -> ResultTurn!String do
  if !exact_uuid(turn_id) do return Err("action_scope_denied") end
  let rows = Pg.query(conn, """
    SELECT public.chat_action_lock_ask($1::bigint, $2::uuid, $3::uuid, $4::uuid) AS allowed
    """, thread_params(thread) ++ [turn_id])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" ->
      Option.ok_or(load_turn(conn, thread, turn_id)?, "action_scope_denied")
    _ -> Err("action_scope_denied")
  end
end

fn require_base(conn :: borrow PgConn, project :: Int, kind :: String, expected :: String) -> Unit!String do
  if kind == "create_alert" do return Ok(()) end
  let rows = Pg.query(conn, "SELECT head_revision FROM public.dashboards WHERE project_id = $1::bigint",
    ["#{project}"])?
  let head = case rows do
    [row] -> Map.get(row, "head_revision")
    _ -> ""
  end
  if head == expected do Ok(()) else Err("action_base_changed") end
end

fn existing_slot(conn :: borrow PgConn, slot :: List<String>, digest :: String) -> Option<String>!String do
  let rows = Pg.query(conn, """
    SELECT id, draft_digest FROM public.chat_pending_actions
    WHERE (project_id, user_id, thread_id, turn_id, call_index) =
          ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint)
    """, slot)?
  case rows do
    [] -> Ok(None)
    [row] when Map.get(row, "draft_digest") == digest -> Ok(Some(Map.get(row, "id")))
    _ -> Err("action_call_conflict")
  end
end

fn allocate(conn :: borrow PgConn, slot :: List<String>, digest :: String, draft :: EncodedDraft) -> String!String do
  let _ = Pg.execute(conn, """
    INSERT INTO public.chat_pending_actions
      (project_id, user_id, thread_id, turn_id, call_index, draft_digest, kind, target_id, base_revision, draft)
    VALUES ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint, $6, $7, $8, nullif($9, '')::bigint, $10::json)
    ON CONFLICT (project_id, user_id, thread_id, turn_id, call_index) DO NOTHING
    """, slot ++ [digest, draft.kind, draft.target_id, draft.base_revision, draft.body])?
  Option.ok_or(existing_slot(conn, slot, digest)?, "action_store_unavailable")
end

## Stage one turn's drafts together. Results are ordered by the per-turn call index.
pub fn stage_actions(pool :: PoolHandle, session_token :: String, source :: ResultTurn,
  drafts :: List<(Int, ActionDraft)>) -> List<StagedAction>!String do
  if List.length(drafts) == 0 do
    return Ok([])
  end
  let indexes = List.map(drafts, fn ((index, _)) -> index end)
  if List.length(indexes) > 10 || Set.size(Set.from_list(indexes)) != List.length(indexes)
    || List.any(indexes, fn index -> index < 0 || index > 9 end) do
    return Err("action_invalid")
  end
  let ordered = List.sort(drafts, fn ((left, _), (right, _)) -> left - right end)
  let prepared = for (index, draft) in ordered do
    let encoded = encode_draft(draft)?
    let digest = Crypto.sha256_hex(Bytes.from_utf8(
      "#{encoded.kind}:#{encoded.target_id}:#{encoded.base_revision}:#{encoded.body}"))
    (index, encoded, digest)
  end
  let thread = result_thread(source.scope)
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let current = authorize(conn, session_token, thread)?
    let turn = authorize_turn(conn, thread, source.scope.turn_id)?
    if turn.scope.cutoff_ns != source.scope.cutoff_ns || !matching_basis(turn.basis, source.basis) do
      return Err("action_authority_changed")
    end
    durable_result_write(conn)?
    let scope = thread_params(thread) ++ [turn.scope.turn_id]
    let staged = for (index, encoded, digest) in prepared do
      let slot = scope ++ ["#{index}"]
      let id = case existing_slot(conn, slot, digest)? do
        Some(id) -> id
        None ->
          if !matching_basis(turn.basis, current) do return Err("action_authority_changed") end
          require_base(conn, thread.project_id, encoded.kind, encoded.base_revision)?
          allocate(conn, slot, digest, encoded)?
      end
      StagedAction { call_index: index, action_id: id, kind: encoded.kind, target_id: encoded.target_id }
    end
    Ok(staged)
  end)
  Result.map_err(result, action_error)
end

## A retry of the same draft returns its original UUID, including after confirmation.
pub fn stage_action(pool :: PoolHandle, session_token :: String, source :: ResultTurn, call_index :: Int,
  draft :: ActionDraft) -> String!String do
  case stage_actions(pool, session_token, source, [(call_index, draft)])? do
    [staged] -> Ok(staged.action_id)
    _ -> Err("action_store_unavailable")
  end
end

fn action_params(key :: ActionKey) -> List<String> do
  thread_params(key.thread) ++ [key.turn_id, key.action_id]
end

fn lock_action(conn :: borrow PgConn, key :: ActionKey) -> Unit!String do
  let rows = Pg.query(conn, """
    SELECT id FROM public.chat_pending_actions
    WHERE (project_id, user_id, thread_id, turn_id, id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::uuid)
    FOR NO KEY UPDATE
    """, action_params(key))?
  case rows do
    [_] -> Ok(())
    _ -> Err("action_scope_denied")
  end
end

fn thread_action_key(conn :: borrow PgConn, thread :: ResultThread, action_id :: String) -> ActionKey!String do
  let rows = Pg.query(conn, """
    SELECT turn_id FROM public.chat_pending_actions
    WHERE (project_id, user_id, thread_id, id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid)
    """, thread_params(thread) ++ [action_id])?
  case rows do
    [row] -> Ok(ActionKey { thread: thread, turn_id: Map.get(row, "turn_id"), action_id: action_id })
    _ -> Err("action_scope_denied")
  end
end

fn read_row(conn :: borrow PgConn, key :: ActionKey, include_draft :: Bool) -> Map<String, String>!String do
  let rows = Pg.query(conn, """
    SELECT kind, target_id, base_revision, draft_digest, effect_version,
      (SELECT head_revision FROM public.dashboards WHERE project_id = $1::bigint) AS head_revision,
      CASE WHEN status = 'pending' AND expires_at <= statement_timestamp() THEN 'expired' ELSE status END AS status,
      CASE WHEN $6::boolean AND status = 'pending' AND expires_at > statement_timestamp() THEN draft END AS draft
    FROM public.chat_pending_actions
    WHERE (project_id, user_id, thread_id, turn_id, id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::uuid)
    """, action_params(key) ++ [Json.encode_bool(include_draft)])?
  case rows do
    [row] -> Ok(row)
    _ -> Err("action_scope_denied")
  end
end

fn receipt(action_id :: String, kind :: String, target :: String, version :: Int) -> ActionReceipt!String do
  let outcome = case kind do
    "save_item" -> ItemSaved(target, version)
    "update_item" -> ItemUpdated(target, version)
    "create_alert" -> AlertCreated(target, version)
    _ -> return Err("action_store_unavailable")
  end
  Ok(ActionReceipt { action_id: action_id, outcome: outcome })
end

fn stored_receipt(id :: String, row :: Map<String, String>) -> ActionReceipt!String do
  let version = Option.ok_or(String.to_int(Map.get(row, "effect_version")), "action_store_unavailable")?
  receipt(id, Map.get(row, "kind"), Map.get(row, "target_id"), version)
end

fn pending_action(key :: ActionKey, turn :: ResultTurn, row :: Map<String, String>) -> PendingAction!String do
  let stamp = ActionStamp { action_id: key.action_id, draft_digest: Map.get(row, "draft_digest") }
  Ok(PendingAction { stamp: stamp, turn: turn, draft: decode_draft(row)? })
end

fn read_action_in(conn :: borrow PgConn,
  key :: ActionKey,
  current :: ResultBasis) -> ActionState!String do
  let turn = authorize_turn(conn, key.thread, key.turn_id)?
  let matches = matching_basis(current, turn.basis)
  let row = read_row(conn, key, matches)?
  case Map.get(row, "status") do
    "pending" ->
      if !matches do
        return Err("action_authority_changed")
      end
      if Map.get(row, "kind") != "create_alert" && Map.get(row, "base_revision") != Map.get(row, "head_revision") do
        return Err("action_base_changed")
      end
      Ok(Pending(pending_action(key, turn, row)?))
    "applied" -> Ok(Applied(stored_receipt(key.action_id, row)?))
    "rejected" -> Ok(Rejected)
    "expired" -> Ok(Expired)
    _ -> Err("action_store_unavailable")
  end
end

## Read the private draft for display or validation. Applied actions yield only
## their receipt, even if another write has advanced the original base.
pub fn read_action(pool :: PoolHandle,
  session_token :: String,
  key :: ActionKey) -> ActionState!String do
  if !exact_uuid(key.action_id) do
    return Err("action_scope_denied")
  end
  let result = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let current = authorize(conn, session_token, key.thread)?
      read_action_in(conn, key, current)
    end)
  Result.map_err(result, action_error)
end

fn review_row(conn :: borrow PgConn, key :: ActionKey) -> ActionReview!String do
  let rows = Pg.query(conn, """
    SELECT action.kind, action.target_id, action.status, action.effect_version,
      left(coalesce(nullif(btrim(CASE WHEN jsonb_typeof(label.title) = 'string'
                             THEN label.title #>> '{}' END), ''), label.fallback), 160) AS title,
      CASE WHEN previous.item IS NOT NULL THEN array_to_string(ARRAY(
        SELECT field FROM unnest(ARRAY['title', 'description', 'query', 'config', 'link', 'layout'])
          WITH ORDINALITY AS editable(field, position)
        WHERE (previous.item -> field) IS DISTINCT FROM (action.draft::jsonb -> field)
        ORDER BY position
      ), ',') END AS changed_fields
    FROM public.chat_pending_actions AS action
    LEFT JOIN public.dashboards AS head ON head.project_id = action.project_id
    LEFT JOIN public.dashboard_revisions AS revision
      ON (revision.project_id, revision.revision) = (action.project_id, action.base_revision)
      AND action.kind = 'update_item' AND action.status = 'pending'
    LEFT JOIN LATERAL (
      SELECT item FROM jsonb_array_elements(revision.snapshot -> 'items') AS items(item)
      WHERE item ->> 'id' = action.target_id LIMIT 1
    ) AS previous ON true
    CROSS JOIN LATERAL (
      SELECT CASE action.kind
        WHEN 'save_item' THEN (SELECT item -> 'title'
          FROM jsonb_array_elements(action.draft::jsonb -> 'items') AS items(item)
          WHERE item ->> 'id' = action.target_id LIMIT 1)
        WHEN 'update_item' THEN action.draft::jsonb -> 'title'
        WHEN 'create_alert' THEN action.draft::jsonb -> 'name'
      END AS title,
      CASE action.kind WHEN 'save_item' THEN 'Save dashboard item'
        WHEN 'update_item' THEN 'Update dashboard item'
        WHEN 'create_alert' THEN 'Create alert'
      END AS fallback
    ) AS label
    WHERE (action.project_id, action.user_id, action.thread_id, action.turn_id, action.id) =
          ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::uuid)
      AND action.expires_at > statement_timestamp()
      AND (action.status = 'applied' OR (action.status = 'pending'
        AND (action.kind = 'create_alert' OR action.base_revision IS NOT DISTINCT FROM head.head_revision)
        AND (action.kind != 'update_item' OR previous.item IS NOT NULL)))
    """, action_params(key))?
  case rows do
    [row] when Map.get(row, "status") == "applied" ->
      Ok(AppliedReview(stored_receipt(key.action_id, row)?))
    [row] ->
      let changed = Map.get(row, "changed_fields")
      let fields = if changed == "" do [] else String.split(changed, ",") end
      Ok(PendingReview(Map.get(row, "kind"), Map.get(row, "target_id"), Map.get(row, "title"), fields))
    _ -> Err("action_scope_denied")
  end
end

## Review applies the offer's expiry and original basis to the browser read.
pub fn read_thread_action_review(pool :: PoolHandle, session_token :: String,
  thread :: ResultThread, action_id :: String) -> ActionReview!String do
  if !exact_uuid(action_id) do return Err("action_scope_denied") end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let current = authorize(conn, session_token, thread)?
    let key = thread_action_key(conn, thread, action_id)?
    let turn = authorize_turn(conn, thread, key.turn_id)?
    if !matching_basis(current, turn.basis) do return Err("action_authority_changed") end
    review_row(conn, key)
  end)
  Result.map_err(result, action_error)
end

## The adapter rebuilds and validates the publication from this exact stored
## draft. It can perform expensive reads before any confirmation locks are held.
pub fn prepare_action(pending :: PendingAction,
  adapter :: Fun(PendingAction) -> ActionPublication!String) -> PreparedAction!String do
  let publication = adapter(pending)?
  Ok(PreparedAction { expected: pending.stamp, publication: publication })
end

fn finish_action(conn :: borrow PgConn, key :: ActionKey, status :: String, version :: String) -> Unit!String do
  let count = Pg.execute(conn, """
    UPDATE public.chat_pending_actions
    SET status = $6, effect_version = nullif($7, '')::bigint, draft = NULL
    WHERE (project_id, user_id, thread_id, turn_id, id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::uuid)
      AND status = 'pending'
    """, action_params(key) ++ [status, version])?
  if count == 1 do Ok(()) else Err("action_store_unavailable") end
end

fn publish_dashboard(conn :: borrow PgConn, pending :: PendingAction, base :: Option<Int>,
  details :: ChatDashboardPublication) -> Int!String do
  let expected = Option.map(base, fn version -> "#{version}" end)
  let rows = Pg.query(conn, """
    SELECT public.dashboard_publish_revision($1::bigint, nullif($2, '')::bigint, $3::jsonb,
      'chat', $4, 'chat_confirmation', $5, $6::jsonb) AS version
    """, ["#{pending.turn.scope.project_id}", Option.unwrap_or(expected, ""), details.snapshot,
      pending.stamp.action_id, details.summary, details.changes])
  case rows do
    Ok([row]) -> Option.ok_or(String.to_int(Map.get(row, "version")), "action_effect_failed")
    Err(reason) when String.contains(reason, "dashboard head changed") -> Err("action_base_changed")
    _ -> Err("action_effect_failed")
  end
end

fn publish_alert(conn :: borrow PgConn, pending :: PendingAction, id :: String,
  policy :: String, validation :: String) -> Int!String do
  let scope = pending.turn.scope
  let basis = pending.turn.basis
  let rows = Pg.query(conn, """
    SELECT public.chat_action_publish_alert($1::bigint, $2, $3::jsonb, $4::jsonb,
      $5::uuid, $6::bigint, $7::bigint) AS version
    """, ["#{scope.project_id}", id, policy, validation, scope.user_id,
      "#{basis.registry_epoch}", "#{basis.deletion_epoch}"])?
  case rows do
    [row] ->
      case Map.get(row, "version") do
        "alert_head_conflict" -> Err("action_base_changed")
        "action_channel_changed" -> Err("action_channel_changed")
        value -> Option.ok_or(String.to_int(value), "action_effect_failed")
      end
    _ -> Err("action_effect_failed")
  end
end

fn publish_effect(conn :: borrow PgConn, pending :: PendingAction, publication :: ActionPublication) -> Int!String do
  case (pending.draft, publication) do
    (SaveItem(base, _, _), PublishDashboard(details)) -> publish_dashboard(conn, pending, base, details)
    (UpdateItem(base, _, _), PublishDashboard(details)) -> publish_dashboard(conn, pending, Some(base), details)
    (CreateAlert(id, policy), PublishAlert(validation)) -> publish_alert(conn, pending, id, policy, validation)
    _ -> Err("action_effect_failed")
  end
end

## A trusted adapter prepares the typed publication outside the transaction.
## The store writes it with the stored scope and base through the business CAS.
pub fn confirm_action(pool :: PoolHandle, session_token :: String, key :: ActionKey,
  prepared :: PreparedAction) -> ActionReceipt!String do
  if !exact_uuid(key.action_id) do return Err("action_scope_denied") end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let current = authorize(conn, session_token, key.thread)?
    let turn = authorize_turn(conn, key.thread, key.turn_id)?
    lock_action(conn, key)?
    let matches = matching_basis(current, turn.basis)
    let row = read_row(conn, key, matches)?
    case Map.get(row, "status") do
      "applied" -> return stored_receipt(key.action_id, row)
      "rejected" -> return Err("action_rejected")
      "expired" -> return Err("action_expired")
      "pending" -> ()
      _ -> return Err("action_store_unavailable")
    end
    if !matches do return Err("action_authority_changed") end
    if prepared.expected.action_id != key.action_id || prepared.expected.draft_digest != Map.get(row, "draft_digest") do
      return Err("action_preparation_changed")
    end
    let pending = pending_action(key, turn, row)?
    let kind = Map.get(row, "kind")
    require_base(conn, key.thread.project_id, kind, Map.get(row, "base_revision"))?
    durable_result_write(conn)?
    let version = publish_effect(conn, pending, prepared.publication)?
    finish_action(conn, key, "applied", "#{version}")?
    receipt(key.action_id, kind, Map.get(row, "target_id"), version)
  end)
  Result.map_err(result, action_error)
end

## Resolve a WebSocket confirmation to its stored ask under the signed-in thread.
## Applied actions replay their receipt without running the validator again.
pub fn confirm_thread_action(pool :: PoolHandle,
  session_token :: String,
  thread :: ResultThread,
  action_id :: String,
  adapter :: Fun(PendingAction) -> ActionPublication!String) -> ThreadActionReceipt!String do
  if !exact_uuid(action_id) do
    return Err("action_scope_denied")
  end
  let (key, state) = lookup_thread_action(pool, session_token, thread, action_id)?
  let receipt = case state do
    Applied(existing) -> existing
    Pending(pending) ->
      case prepare_action(pending, adapter) do
        Ok(prepared) -> confirm_action(pool, session_token, key, prepared)?
        Err(reason) ->
          # Another confirmation may have published while validation was running.
          case lookup_thread_action(pool, session_token, thread, action_id) do
            Ok((_, Applied(existing))) -> existing
            _ -> return Err(reason)
          end
      end
    Rejected -> return Err("action_rejected")
    Expired -> return Err("action_expired")
  end
  Ok(ThreadActionReceipt { turn_id: key.turn_id, receipt: receipt })
end

fn lookup_thread_action(pool :: PoolHandle, session_token :: String,
  thread :: ResultThread, action_id :: String) -> (ActionKey, ActionState)!String do
  let lookup = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let current = authorize(conn, session_token, thread)?
      let key = thread_action_key(conn, thread, action_id)?
      Ok((key, read_action_in(conn, key, current)?))
    end)
  Result.map_err(lookup, action_error)
end

pub fn reject_action(pool :: PoolHandle, session_token :: String, key :: ActionKey) -> ActionState!String do
  if !exact_uuid(key.action_id) do return Err("action_scope_denied") end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = authorize(conn, session_token, key.thread)?
    let _ = authorize_turn(conn, key.thread, key.turn_id)?
    lock_action(conn, key)?
    let row = read_row(conn, key, false)?
    case Map.get(row, "status") do
      "pending" ->
        durable_result_write(conn)?
        finish_action(conn, key, "rejected", "")?
        Ok(Rejected)
      "applied" -> Ok(Applied(stored_receipt(key.action_id, row)?))
      "rejected" -> Ok(Rejected)
      "expired" -> Ok(Expired)
      _ -> Err("action_store_unavailable")
    end
  end)
  Result.map_err(result, action_error)
end

pub fn purge_expired_actions(pool :: PoolHandle, limit :: Int) -> Int!String do
  if limit < 1 || limit > 1000 do return Err("action_invalid") end
  let result = Pool.query(pool, "SELECT public.chat_action_purge_expired($1::integer) AS cleared",
    ["#{limit}"])
  case result do
    Ok([row]) -> Option.ok_or(String.to_int(Map.get(row, "cleared")), "action_store_unavailable")
    _ -> Err("action_store_unavailable")
  end
end
