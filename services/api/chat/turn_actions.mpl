from ActionDraft import ActionDraft
from Chat.Dispatch import ChatDispatchArtifact
from Chat.Turn import ChatTurnArtifact
from ChatActions import StagedAction, stage_actions
from ChatCreateAlert import PendingChatAlert
from ChatToolScope import ChatToolScope
from ChatUpdateItem import UpdateItemDraft
from RecordJson import JsonValue, encode_json_value, parse_json_value
from ResultAuthority import ResultTurn
from SaveItem import SaveItemDraft, SaveItemReplayKey

fn verify_draft_scope(turn :: ResultTurn, scope :: ChatToolScope, registry :: Int, deletion :: Int) -> Unit!String do
  let expected = turn.scope
  if scope.org_id != expected.org_id || scope.project_id != expected.project_id
    || scope.user_id != expected.user_id || scope.thread_id != expected.thread_id
    || scope.turn_id != expected.turn_id || scope.cutoff_ns != expected.cutoff_ns do
    return Err("action_scope_denied")
  end
  if registry != turn.basis.registry_epoch || deletion != turn.basis.deletion_epoch do
    return Err("action_authority_changed")
  end
  Ok(())
end

fn alert_rule_id(policy :: String) -> String!String do
  case parse_json_value(policy) do
    Ok(JsonObject(fields)) ->
      let ids = for (name, value) in fields when name == "id" do
        value
      end
      case ids do
        [JsonString(id)] -> Ok(id)
        _ -> Err("action_invalid")
      end
    _ -> Err("action_invalid")
  end
end

## Pass the authenticated turn and its checked tool artifacts after the answer loop.
## The returned records identify the drafts for the developer's confirmation UI.
pub fn stage_turn_actions(pool :: PoolHandle, session_token :: String, turn :: ResultTurn,
  artifacts :: List<ChatTurnArtifact>) -> List<StagedAction>!String do
  let drafts = for item in artifacts do
    let index = item.call_index
    case item.artifact do
      DispatchedSave(draft) ->
        verify_draft_scope(turn, draft.scope, draft.registry_epoch, draft.deletion_epoch)?
        if draft.replay.turn_id != turn.scope.turn_id || draft.replay.call_index != index do
          return Err("action_invalid")
        end
        [(index, SaveItem(draft.expected_head, draft.item_id, draft.snapshot))]
      DispatchedUpdate(draft) ->
        verify_draft_scope(turn, draft.scope, draft.registry_epoch, draft.deletion_epoch)?
        if draft.idempotency_key != "#{turn.scope.turn_id}:#{index}" do
          return Err("action_invalid")
        end
        let body = Result.map_err(encode_json_value(draft.replacement), fn _ -> "action_invalid" end)?
        [(index, UpdateItem(draft.expected_head, draft.item_id, body))]
      DispatchedAlert(draft) ->
        verify_draft_scope(turn, draft.scope, draft.registry_epoch, draft.deletion_epoch)?
        if draft.call_index != index do
          return Err("action_invalid")
        end
        [(index, CreateAlert(alert_rule_id(draft.policy)?, draft.policy))]
      _ -> []
    end
  end
  stage_actions(pool, session_token, turn, List.flatten(drafts))
end
