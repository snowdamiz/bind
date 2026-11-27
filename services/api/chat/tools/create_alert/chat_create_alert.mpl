from Alerts.Spec import AlertQuery, RuleSpec, decode_rule, lookup, object
from ChatToolContract import ChatToolCall, ChatToolInputError, ChatToolKind
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type AlertCoverage<T> do
  Available(T)
  Unavailable
  Stale
end

pub struct AlertPreviewBasis do
  scope :: ChatToolScope
  deletion :: DeletionDecision
  registry_epoch :: Int
end

pub struct AlertSnapshot do
  project_id :: Int
  policy_sha256 :: String
  horizon_ns :: Int
  deletion_epoch :: Int
  registry_epoch :: Int
end deriving(Eq)

pub struct AlertPreviewRequest do
  basis :: AlertPreviewBasis
  rule :: RuleSpec
  snapshot :: AlertSnapshot
  current_from_ns :: Int
  backtest_from_ns :: Int
  max_instances :: Int
end

pub struct AlertReading do
  instance :: String
  value :: Float
end

pub struct AlertCurrentValue do
  snapshot :: AlertSnapshot
  from_ns :: Int
  values :: List<AlertReading>
end

pub struct AlertBacktest do
  snapshot :: AlertSnapshot
  from_ns :: Int
  incident_openings :: Int
end

pub struct AlertPreviewEvidence do
  current :: AlertCoverage<AlertCurrentValue>
  backtest :: AlertCoverage<AlertBacktest>
end

## Available evidence attests to both the requested interval and any
## additional source windows needed to evaluate the rule.
pub struct AlertPreviewReaders do
  watermark :: Fun(AlertPreviewBasis) -> Option<Int>
  evidence :: Fun(AlertPreviewRequest) -> AlertPreviewEvidence
end

pub struct PendingChatAlert do
  scope :: ChatToolScope
  call_index :: Int
  policy :: String
  registry_epoch :: Int
  deletion_epoch :: Int
  evidence :: AlertPreviewEvidence
end

fn failure(code :: String, path :: String) -> ChatToolInputError =
  ChatToolInputError { code: code, path: path }

fn channel_ids(invocation :: ChatToolCall) -> List<JsonValue>!ChatToolInputError do
  let invalid = failure("invalid_channel_ids", "arguments.channel_ids")
  if !Map.has_key(invocation.arguments, "channel_ids") do return Err(invalid) end
  case Map.get(invocation.arguments, "channel_ids") do
    JsonArray(ids) when List.length(ids) >= 1 && List.length(ids) <= 16 -> Ok(ids)
    _ -> Err(invalid)
  end
end

fn checked_policy(invocation :: ChatToolCall, scope :: ChatToolScope, call_index :: Int,
  channels :: List<JsonValue>) -> RuleSpec!ChatToolInputError do
  let invalid = failure("invalid_rule", "arguments.rule")
  if !Map.has_key(invocation.arguments, "rule") do return Err(invalid) end
  let fields = case Map.get(invocation.arguments, "rule") do
    JsonObject(fields) -> fields
    _ -> return Err(invalid)
  end
  for reserved in ["id", "ownership", "channels"] do
    if lookup(fields, reserved) != None do
      return Err(failure("invalid_rule", "arguments.rule." <> reserved))
    end
  end
  let provenance_error = failure("invalid_rule", "arguments.rule.provenance")
  let provenance = case lookup(fields, "provenance") do
    Some(value) -> Result.map_err(object(value, ["reason"]), fn _ -> provenance_error end)?
    None -> []
  end
  case lookup(provenance, "reason") do
    Some(JsonString(reason)) when String.trim(reason) != "" && String.length(reason) <= 500 -> ()
    None -> ()
    _ -> return Err(provenance_error)
  end

  let seed = Json.encode(json { turn_id: scope.turn_id, call_index: call_index })
  let id = "alr_" <> Crypto.sha256_hex(Bytes.from_utf8(seed))
  let version = Option.unwrap_or(lookup(fields, "spec_version"), JsonNumber("1"))
  let fields = List.filter(fields, fn((key, _)) -> key != "provenance" && key != "spec_version" end)
    ++ [("id", JsonString(id)),
        ("spec_version", version),
        ("provenance", JsonObject([("created_by", JsonString("chat"))] ++ provenance))]
  let rule = Result.map_err(
    decode_rule(JsonObject(fields), id, scope.cutoff_ns, "user"),
    fn _ -> invalid end)?
  # The HTTP validator supports project defaults. Replace that field only after
  # validating the policy and require the explicit IDs to pass scoped authority.
  let normalized = case parse_json_value(rule.document) do
    Ok(JsonObject(entries)) -> entries
    _ -> return Err(invalid)
  end
  let exact = List.map(normalized, fn((key, value)) ->
    (key, if key == "channels" do JsonArray(channels) else value end)
  end)
  let policy = Result.map_err(encode_json_value(JsonObject(exact)), fn _ -> invalid end)?
  Ok(%{rule | document: policy})
end

fn read_basis(conn :: borrow PgConn, scope :: ChatToolScope,
  channels :: String) -> AlertPreviewBasis!String do
  let authority = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "chat_scope_denied" end)?
  let project = "#{scope.project_id}"
  let edit = Pg.query(conn,
    "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed", [project, scope.user_id])?
  case edit do
    [row] when Map.get(row, "allowed") == "t" -> ()
    _ -> return Err("alert_edit_denied")
  end
  let eligibility = Pg.query(conn,
    """
    WITH listing AS MATERIALIZED (
      SELECT public.notification_channel_list($1::bigint) AS body
    )
    SELECT body->>'status' AS status, NOT EXISTS (
      SELECT FROM jsonb_array_elements_text($2::jsonb) AS requested(id)
      WHERE NOT EXISTS (
        SELECT FROM jsonb_array_elements(body->'channels') AS channel
        WHERE channel->>'channel_id' = requested.id AND channel->>'status' = 'active'
      )
    ) AS eligible FROM listing
    """, [project, channels])?
  case eligibility do
    [row] when Map.get(row, "status") == "listed" ->
      if Map.get(row, "eligible") != "t" do return Err("channel_ineligible") end
    _ -> return Err("alert_authority_changed")
  end
  let rows = Pg.query(conn,
    """
    SELECT basis.registry_epoch::text, journal.epoch::text, journal.decision, journal.rec_seqs::text
    FROM public.dashboard_save_basis($1::bigint) AS basis
    CROSS JOIN public.deletion_read_snapshot($1::bigint) AS journal
    WHERE basis.deletion_epoch = journal.epoch AND journal.decision = 'exclude_records'
    """, [project])?
  let deletion = decode_deletion_snapshot(rows, scope.project_id)?
  if deletion.epoch != authority.deletion_epoch do return Err("alert_authority_changed") end
  case rows do
    [row] ->
      let registry = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")), "alert_unavailable")?
      Ok(AlertPreviewBasis { scope: scope, deletion: deletion, registry_epoch: registry })
    _ -> Err("alert_unavailable")
  end
end

fn authority_error(code :: String) -> ChatToolInputError do
  case code do
    "channel_ineligible" -> failure("channel_ineligible", "arguments.channel_ids")
    "chat_scope_denied" | "alert_edit_denied" | "alert_authority_changed" -> failure(code, "")
    _ -> failure("alert_unavailable", "")
  end
end

fn minute_ns() -> Int = 60_000_000_000

fn checked_current(report :: AlertCoverage<AlertCurrentValue>,
  request :: AlertPreviewRequest) -> AlertCoverage<AlertCurrentValue> do
  case report do
    AlertCoverage.Available(value) ->
      if value.snapshot != request.snapshot || value.from_ns != request.current_from_ns do
        return AlertCoverage.Stale
      end
      let count = List.length(value.values)
      if count > request.max_instances do return AlertCoverage.Unavailable end
      let instances = List.map(value.values, fn reading -> reading.instance end)
      let max_float = 1.7976931348623157e308
      if Set.size(Set.from_list(instances)) != count
        || !List.all(value.values, fn reading ->
          Bytes.length(Bytes.from_utf8(reading.instance)) <= 512
            && !String.contains(reading.instance, "\0")
            && reading.value >= -max_float && reading.value <= max_float end) do
        return AlertCoverage.Unavailable
      end
      report
    _ -> report
  end
end

fn checked_backtest(report :: AlertCoverage<AlertBacktest>,
  request :: AlertPreviewRequest) -> AlertCoverage<AlertBacktest> do
  case report do
    AlertCoverage.Available(value) ->
      if value.snapshot != request.snapshot || value.from_ns != request.backtest_from_ns do
        return AlertCoverage.Stale
      end
      let cadence_minutes = case request.rule.cadence do
        "1m" -> 1
        "5m" -> 5
        "15m" -> 15
        _ -> 60
      end
      let slots = (request.snapshot.horizon_ns - request.backtest_from_ns) / (cadence_minutes * minute_ns())
      let max_openings = slots * request.max_instances
      if value.incident_openings < 0 || value.incident_openings > max_openings do
        return AlertCoverage.Unavailable
      end
      report
    _ -> report
  end
end

fn preview(readers :: AlertPreviewReaders, basis :: AlertPreviewBasis,
  rule :: RuleSpec) -> AlertPreviewEvidence do
  let unavailable = AlertPreviewEvidence {
    current: AlertCoverage.Unavailable, backtest: AlertCoverage.Unavailable
  }
  let max_instances = case rule.query do
    AlertQuery.NoQuery -> return unavailable
    AlertQuery.Rollup(spec) -> if spec.groups == [] do 1 else 50 end
    AlertQuery.Ir(fields) -> if lookup(fields, "kind") == Some(JsonString("breakdown")) do 50 else 1 end
  end
  let watermark = case readers.watermark(basis) do
    Some(mark) when mark > 0 -> mark
    _ -> return unavailable
  end
  let minute = minute_ns()
  if basis.scope.cutoff_ns - watermark > 5 * minute do
    return AlertPreviewEvidence { current: AlertCoverage.Stale, backtest: AlertCoverage.Stale }
  end
  let latest = basis.scope.cutoff_ns - rule.delay_ns
  let horizon = (if watermark < latest do watermark else latest end) / minute * minute
  let current_from = horizon - rule.window_ns
  let backtest_from = horizon - 14 * 1440 * minute
  if current_from < 0 || backtest_from < 0 do return unavailable end
  let request = AlertPreviewRequest {
    basis: basis, rule: rule,
    snapshot: AlertSnapshot {
      project_id: basis.scope.project_id, policy_sha256: Crypto.sha256_hex(Bytes.from_utf8(rule.document)),
      horizon_ns: horizon, deletion_epoch: basis.deletion.epoch, registry_epoch: basis.registry_epoch
    },
    current_from_ns: current_from, backtest_from_ns: backtest_from, max_instances: max_instances
  }
  let evidence = readers.evidence(request)
  AlertPreviewEvidence { current: checked_current(evidence.current, request),
    backtest: checked_backtest(evidence.backtest, request) }
end

## The trusted readers attest coverage of the requested intervals and apply the
## supplied deletion journal. An aggregate source that cannot exclude deleted
## records must return unavailable when exclusions exist.
pub fn prepare_create_alert(pool :: PoolHandle, invocation :: ChatToolCall,
  scope :: ChatToolScope, call_index :: Int,
  readers :: AlertPreviewReaders) -> PendingChatAlert!ChatToolInputError do
  if invocation.tool != ChatToolKind.CreateAlert do return Err(failure("wrong_tool", "name")) end
  if scope.turn_id == "" || scope.cutoff_ns <= 0 || call_index < 0 || call_index >= 10 do
    return Err(failure("invalid_alert_replay_key", ""))
  end
  let ids = channel_ids(invocation)?
  let channels = Result.map_err(encode_json_value(JsonArray(ids)),
    fn _ -> failure("invalid_channel_ids", "arguments.channel_ids") end)?
  let rule = checked_policy(invocation, scope, call_index, ids)?
  let basis = Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) ->
    read_basis(conn, scope, channels) end), authority_error)?
  let evidence = preview(readers, basis, rule)
  let final = Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) ->
    read_basis(conn, scope, channels) end), authority_error)?
  if final.deletion.epoch != basis.deletion.epoch || final.registry_epoch != basis.registry_epoch do
    return Err(failure("alert_authority_changed", ""))
  end
  Ok(PendingChatAlert { scope: scope, call_index: call_index, policy: rule.document,
    registry_epoch: basis.registry_epoch, deletion_epoch: basis.deletion.epoch, evidence: evidence })
end

fn coverage_status<T>(coverage :: AlertCoverage<T>) -> String do
  case coverage do
    AlertCoverage.Available(_) -> "available"
    AlertCoverage.Unavailable -> "unavailable"
    AlertCoverage.Stale -> "stale"
  end
end

pub fn create_alert_model_output(result :: PendingChatAlert!ChatToolInputError) -> Json do
  case result do
    Ok(draft) -> json { status: "pending_review", current: coverage_status(draft.evidence.current),
      backtest: coverage_status(draft.evidence.backtest) }
    Err(error) -> json { status: "error", code: error.code, path: error.path }
  end
end
