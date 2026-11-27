from DashboardRuns import DashboardRunRef
from FirstEvents import FirstEventsAdmission, FirstStructuredEventsSignal, admit_first_structured_events

fn receipt(status :: String, signal :: FirstStructuredEventsSignal) -> Json do
  json {
    status: status,
    first_event_ns: signal.first_event_ns,
    published_event_types: signal.published_event_types,
    total_events: signal.total_events
  }
end

fn exercise(pool :: PoolHandle) -> Json!String do
  let project = Option.ok_or(String.to_int(Env.get("PROJECT", "")), "project missing")?
  let run = DashboardRunRef { project_id: project, org_id: Env.get("ORG", ""), run_id: Env.get("RUN", "") }
  case admit_first_structured_events(pool, run)? do
    FirstEventsAdmitted(signal) -> Ok(receipt("admitted", signal))
    FirstEventsReplay(signal) -> Ok(receipt("replay", signal))
    FirstEventsUnavailable(status) -> Ok(json { status: status })
  end
end

fn main() -> Unit do
  let pool = case Pool.open(Env.get("DB", ""), 1, 2, 4000) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  let result = exercise(pool)
  Pool.close(pool)
  case result do
    Ok(value) -> println(Json.encode(value))
    Err(reason) -> panic(reason)
  end
end
