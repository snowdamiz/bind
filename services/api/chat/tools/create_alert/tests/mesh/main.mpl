from ChatCreateAlert import (
  AlertBacktest, AlertCoverage, AlertCurrentValue, AlertPreviewBasis, AlertPreviewEvidence,
  AlertPreviewReaders, AlertPreviewRequest, AlertReading, create_alert_model_output, prepare_create_alert
)
from ChatToolContract import decode_chat_tool_call
from ChatToolScope import ChatToolScope
from DeletionJournal import DeletionDecision
from EventVisibility import EventDeletionJournal, EventDeletions

fn integer(name :: String) -> Int do
  Option.unwrap_or(String.to_int(Env.get(name, "")), 0)
end

fn open_pool(name :: String) -> PoolHandle do
  case Pool.open(Env.get(name, ""), 1, 1, 5000) do
    Ok(pool) -> pool
    Err(reason) -> panic(reason)
  end
end

fn advance_deletion(basis :: AlertPreviewBasis) -> Unit do
  let admin = open_pool("FIXTURE_ADMIN_URL")
  let result = Repo.transaction(admin, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL ROLE bind_worker", [])?
    let _ = Pg.query(conn,
      "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [basis.scope.org_id, "#{basis.scope.project_id}"])?
    Pg.query(conn,
      """
      SELECT public.deletion_append_request($1::bigint, '80000000-0000-4000-8000-000000000010',
        '{"kind":"record_ids"}', ARRAY[200]::public.event_rec_seq[])
      """, ["#{basis.scope.project_id}"])
  end)
  Pool.close(admin)
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn read_fixture(request :: AlertPreviewRequest, mode :: String) -> AlertPreviewEvidence do
  let cutoff = request.basis.scope.cutoff_ns
  let minute = 60_000_000_000
  let horizon = if mode == "fresh_watermark" do cutoff - minute else cutoff - 2 * minute end
  if mode == "must_not_read" || mode == "no_watermark" || mode == "stale_watermark"
    || request.basis.scope.project_id != integer("FIXTURE_PROJECT")
    || request.basis.scope.org_id != Env.get("FIXTURE_ORG", "")
    || request.basis.scope.user_id != Env.get("FIXTURE_USER", "")
    || request.basis.scope.thread_id != Env.get("FIXTURE_THREAD", "")
    || request.basis.scope.turn_id != Env.get("FIXTURE_TURN", "")
    || request.snapshot.horizon_ns != horizon
    || request.current_from_ns != request.snapshot.horizon_ns - 5 * minute
    || request.backtest_from_ns != request.snapshot.horizon_ns - 14 * 1440 * minute do
    panic("unexpected evidence read")
  end
  let decision :: DeletionDecision = request.basis.deletion
  let journal :: EventDeletionJournal = decision.journal
  case journal.deletions do
    EventDeletions.ExcludeRecords([record]) ->
      if U64.to_string(record) != "100" do panic("wrong exclusion") end
    _ -> panic("missing exclusion")
  end
  if mode == "deletion_changed" do advance_deletion(request.basis) end
  let readings = if mode == "empty_current" do [] else
    let size = if mode == "too_many_instances" do 51 else request.max_instances end
    for index in 0..size do
      AlertReading { instance: "private-instance-#{index}", value: 12.5 }
    end
  end
  let current = AlertCoverage.Available(AlertCurrentValue {
    snapshot: request.snapshot, from_ns: request.current_from_ns, values: readings
  })
  let history = AlertBacktest { snapshot: request.snapshot, from_ns: request.backtest_from_ns,
    incident_openings: if mode == "unbounded_backtest" do 1_008_001 else 3 end }
  let backtest = case mode do
    "unavailable_backtest" -> AlertCoverage.Unavailable
    "stale_backtest" -> AlertCoverage.Available(%{history | from_ns: history.from_ns + minute})
    "foreign_backtest" -> AlertCoverage.Available(%{history |
      snapshot: %{history.snapshot | project_id: request.basis.scope.project_id + 1}})
    "stale_epoch" -> AlertCoverage.Available(%{history |
      snapshot: %{history.snapshot | deletion_epoch: request.snapshot.deletion_epoch - 1}})
    "different_policy" -> AlertCoverage.Available(%{history |
      snapshot: %{history.snapshot | policy_sha256: "other-rule"}})
    _ -> AlertCoverage.Available(history)
  end
  AlertPreviewEvidence { current: current, backtest: backtest }
end

fn parse_fixture_json(raw :: String) -> Json do
  case Json.parse(raw) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
end

fn report_current(current :: AlertCoverage<AlertCurrentValue>) -> Json do
  case current do
    AlertCoverage.Available(report) ->
      let values = for reading in report.values do
        json { instance: reading.instance, value: reading.value }
      end
      let array = parse_fixture_json("[" <> String.join(List.map(values, Json.encode), ",") <> "]")
      json { horizon_ns: report.snapshot.horizon_ns, from_ns: report.from_ns, values: array }
    _ -> parse_fixture_json("null")
  end
end

fn report_history(backtest :: AlertCoverage<AlertBacktest>) -> Json do
  case backtest do
    AlertCoverage.Available(report) -> json { from_ns: report.from_ns,
      until_ns: report.snapshot.horizon_ns, incident_openings: report.incident_openings,
      policy_sha256: report.snapshot.policy_sha256 }
    _ -> parse_fixture_json("null")
  end
end

fn main() -> Unit do
  let pool = open_pool("FIXTURE_DATABASE_URL")
  let scope = ChatToolScope {
    project_id: integer("FIXTURE_PROJECT"),
    org_id: Env.get("FIXTURE_ORG", ""),
    user_id: Env.get("FIXTURE_USER", ""),
    thread_id: Env.get("FIXTURE_THREAD", ""),
    turn_id: Env.get("FIXTURE_TURN", ""),
    cutoff_ns: integer("FIXTURE_CUTOFF")
  }
  let mode = Env.get("FIXTURE_MODE", "")
  let readers = AlertPreviewReaders {
    watermark: fn(basis) do
      case mode do
        "must_not_read" -> panic("unexpected watermark read")
        "no_watermark" -> None
        "stale_watermark" -> Some(basis.scope.cutoff_ns - 300_000_000_001)
        "fresh_watermark" -> Some(basis.scope.cutoff_ns + 1)
        _ -> Some(basis.scope.cutoff_ns - 90_000_000_000)
      end
    end,
    evidence: fn(request) -> read_fixture(request, mode) end
  }
  let result = case decode_chat_tool_call(Env.get("FIXTURE_TOOL", "create_alert"), Env.get("FIXTURE_CALL", "")) do
    Ok(invocation) -> prepare_create_alert(pool, invocation, scope, integer("FIXTURE_INDEX"), readers)
    Err(error) -> Err(error)
  end
  Pool.close(pool)
  let model = create_alert_model_output(result)
  let output = case result do
    Ok(draft) -> json { model: model, review: draft.policy, current: report_current(draft.evidence.current),
      backtest: report_history(draft.evidence.backtest), deletion_epoch: draft.deletion_epoch,
      registry_epoch: draft.registry_epoch, turn_id: draft.scope.turn_id, call_index: draft.call_index }
    Err(_) -> json { model: model }
  end
  println(Json.encode(output))
end
