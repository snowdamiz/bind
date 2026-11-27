from Alerts.Execution import SaveError, validate_execution
from Alerts.Spec import RuleSpec, decode_rule, lookup, object
from DashboardReferences import dashboard_member
from PatchSnapshot import put_member, remove_member, same_value
from QueryExecution import QueryExecutor, QueryScope
from RecordJson import JsonValue, parse_json_value

fn invalid_rule(_reason :: String) -> String = "action_validation_rule"

fn decode_policy(id :: String, policy :: String, now_ns :: Int) -> RuleSpec!String do
  let stored = Result.map_err(parse_json_value(policy), invalid_rule)?
  let provenance = Result.map_err(object(dashboard_member(stored, "provenance"), ["created_by", "reason"]),
    invalid_rule)?
  if lookup(provenance, "created_by") != Some(JsonString("chat")) do
    return Err("action_validation_rule")
  end
  case dashboard_member(stored, "channels") do
    JsonArray(ids) when ids != [] && List.length(ids) <= 16 ->
      let channels = for channel in ids do
        case channel do
          JsonString(id) -> id
          _ -> return Err("action_validation_rule")
        end
      end
      if Set.size(Set.from_list(channels)) != List.length(channels) do
        return Err("action_validation_rule")
      end
    _ -> return Err("action_validation_rule")
  end
  # The regular rule decoder validates project-default channels. The pending
  # store checks and locks the explicit channel selection during publication.
  let candidate = put_member(stored, "channels", JsonArray([]))
  let rule = Result.map_err(decode_rule(remove_member(candidate, "ownership"), id, now_ns, "user"), invalid_rule)?
  let canonical = Result.map_err(parse_json_value(rule.document), invalid_rule)?
  if !same_value(candidate, canonical) do return Err("action_validation_rule") end
  Ok(%{rule | document: policy})
end

pub fn validate_chat_alert(pool :: PoolHandle, executor :: Option<QueryExecutor>, org :: String,
  scope :: QueryScope, id :: String, policy :: String, now_ns :: Int) -> String!String do
  let rule = decode_policy(id, policy, now_ns)?
  case validate_execution(pool, executor, org, scope, rule, now_ns) do
    Ok(validation) -> Ok(validation)
    Err(SaveError.InvalidRule(_)) -> Err("action_validation_rule")
    Err(SaveError.QueryUnavailable) -> Err("action_validation_unavailable")
  end
end
