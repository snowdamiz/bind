from DashboardRuns import DashboardRunRef

pub struct FirstStructuredEventsSignal do
  first_event_ns :: Int
  published_event_types :: Int
  total_events :: Int
end

pub type FirstEventsAdmission do
  FirstEventsAdmitted(FirstStructuredEventsSignal)
  FirstEventsReplay(FirstStructuredEventsSignal)
  FirstEventsUnavailable(String)
end

fn required_int(row :: Map<String, String>, key :: String) -> Int!String do
  Option.ok_or(String.to_int(Map.get(row, key)), "invalid first structured events receipt: #{key}")
end

## Counts stop at the trigger thresholds. Reuse run_id to recover the admitted signal.
pub fn admit_first_structured_events(pool :: PoolHandle, run :: DashboardRunRef) -> FirstEventsAdmission!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5000ms'", [])?
    let _ = Pg.query(conn,
      "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [run.org_id, "#{run.project_id}"])?
    let rows = Pg.query(conn,
      "SELECT * FROM public.dashboard_admit_first_events($1::bigint, $2::uuid)",
      ["#{run.project_id}", run.run_id])?
    case rows do
      [row] ->
        let status = Map.get(row, "status")
        if status != "admitted" && status != "replay" do
          return Ok(FirstEventsUnavailable(status))
        end
        let signal = FirstStructuredEventsSignal {
          first_event_ns: required_int(row, "first_event_ns")?,
          published_event_types: required_int(row, "published_event_types")?,
          total_events: required_int(row, "total_events")?
        }
        if status == "admitted" do
          Ok(FirstEventsAdmitted(signal))
        else
          Ok(FirstEventsReplay(signal))
        end
      _ -> Err("missing first structured events receipt")
    end
  end)
end
