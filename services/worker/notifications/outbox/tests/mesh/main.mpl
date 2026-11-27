from NotificationOutbox import (
  NotificationProject, NotificationMessage, NotificationLease, NotificationOutcome,
  enqueue_notification, read_notification, claim_notification, authorize_notification, finish_notification
)

fn scope(conn :: borrow PgConn, project :: NotificationProject) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [project.org_id, "#{project.project_id}"])?
  Ok(())
end

fn message() -> NotificationMessage!String do
  let sequence = Option.ok_or(String.to_int(Env.get("OUTBOX_SEQUENCE", "1")), "invalid sequence")?
  let payload = Json.parse(Env.get("OUTBOX_PAYLOAD", "{}"))?
  Ok(NotificationMessage { source_id: Env.get("OUTBOX_SOURCE", ""), sequence: sequence,
    kind: Env.get("OUTBOX_KIND", "test"), channel_id: Env.get("OUTBOX_CHANNEL", ""),
    transport: Env.get("OUTBOX_TRANSPORT", ""), payload: payload })
end

fn observe(conn :: borrow PgConn, project :: NotificationProject) -> Json!String do
  let rows = Pg.query(conn, """
    SELECT public.alert_observe_incident($1::bigint, $2, 1, 0, $3, $4::timestamptz, $5, 19.4, '{}'::jsonb)::text AS receipt
    """, ["#{project.project_id}", Env.get("OUTBOX_RULE", ""), Env.get("OUTBOX_INSTANCE", ""),
      Env.get("OUTBOX_HORIZON", ""), Env.get("OUTBOX_KIND", "")])?
  case rows do
    [row] -> Json.parse(Map.get(row, "receipt"))
    _ -> Err("fixture observation did not return a receipt")
  end
end

fn apply_observation(conn :: borrow PgConn, project :: NotificationProject) -> Json!String do
  let observed = observe(conn, project)?
  let status = Json.as_string(Json.object_get(observed, "status")?)?
  if status != "applied" do
    return Ok(json { observation: observed })
  end
  let base = message()?
  let source = Json.as_string(Json.object_get(observed, "incident_id")?)?
  let sequence_text = Json.as_string(Json.object_get(observed, "event_sequence")?)?
  let sequence = Option.ok_or(String.to_int(sequence_text), "invalid event sequence")?
  # Submit the requested kind even for a suppressed event to exercise the storage check.
  let queued = enqueue_notification(conn, project.project_id, NotificationMessage {
    source_id: source, sequence: sequence, channel_id: base.channel_id, kind: base.kind,
    transport: base.transport, payload: base.payload
  })?
  if Env.get("OUTBOX_ROLLBACK", "") == "yes" do
    return Err("fixture rollback")
  end
  Ok(json { observation: observed, enqueue: queued })
end

fn run(pool :: PoolHandle, project :: NotificationProject) -> Json!String do
  let key = Env.get("OUTBOX_KEY", "")
  let lease = NotificationLease { message_key: key, token: Env.get("OUTBOX_TOKEN", "") }
  case Env.get("OUTBOX_COMMAND", "") do
    "observe" -> Repo.transaction(pool, fn(conn :: borrow PgConn) do
      scope(conn, project)?
      apply_observation(conn, project)
    end)
    "enqueue" -> Repo.transaction(pool, fn(conn :: borrow PgConn) do
      scope(conn, project)?
      enqueue_notification(conn, project.project_id, message()?)
    end)
    "claim" -> claim_notification(pool, project)
    "read" -> read_notification(pool, project, key)
    "authorize" -> authorize_notification(pool, project, lease)
    "sent" -> finish_notification(pool, project, lease, NotificationOutcome.Sent)
    "retry" ->
      let outcome = case String.to_int(Env.get("OUTBOX_RETRY_AFTER", "")) do
        Some(seconds) -> NotificationOutcome.SlackRetryAfter(seconds)
        None -> NotificationOutcome.Retry
      end
      finish_notification(pool, project, lease, outcome)
    "dead" -> finish_notification(pool, project, lease, NotificationOutcome.Dead)
    _ -> Err("unknown fixture command")
  end
end

fn fixture() -> Json!String do
  let id = Option.ok_or(String.to_int(Env.get("OUTBOX_PROJECT", "")), "missing project")?
  let project = NotificationProject { project_id: id, org_id: Env.get("OUTBOX_ORG", "") }
  let pool = Pool.open(Env.get("OUTBOX_DATABASE", ""), 1, 1, 5000)?
  let result = run(pool, project)
  Pool.close(pool)
  result
end

fn main() do
  case fixture() do
    Ok(result) ->
      println(Json.encode(result))
      if Env.get("OUTBOX_HOLD", "") == "yes" do
        Timer.sleep(30000)
      end
    Err(reason) -> println(Json.encode(json { fixture_error: reason }))
  end
end
