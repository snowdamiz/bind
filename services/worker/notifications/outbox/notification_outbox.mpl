pub struct NotificationProject do
  org_id :: String
  project_id :: Int
end

pub struct NotificationMessage do
  source_id :: String
  channel_id :: String
  transport :: String
  kind :: String
  sequence :: Int
  payload :: Json
end

pub struct NotificationLease do
  message_key :: String
  token :: String
end

pub type NotificationOutcome do
  Sent
  Retry
  SlackRetryAfter(Int)
  Dead
end

fn outbox_query(conn :: borrow PgConn, sql :: String, args :: List<String>) -> Json!String do
  let rows = Pg.query(conn, sql, args)?
  case rows do
    [row] -> Json.parse(Map.get(row, "receipt"))
    _ -> Err("notification outbox did not return a receipt")
  end
end

fn scoped_query(pool :: PoolHandle, project :: NotificationProject, sql :: String, args :: List<String>) -> Json!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [project.org_id, "#{project.project_id}"])?
    outbox_query(conn, sql, ["#{project.project_id}"] ++ args)
  end)
end

# Use the connection where alert_observe_incident and the evaluator state write run.
pub fn enqueue_notification(conn :: borrow PgConn, project_id :: Int, message :: NotificationMessage) -> Json!String do
  outbox_query(conn, """
    SELECT public.notification_outbox_enqueue($1::bigint, $2::uuid, $3, $4, $5, $6::bigint, $7::jsonb)::text AS receipt
    """, ["#{project_id}", message.source_id, message.channel_id, message.transport, message.kind,
      "#{message.sequence}", Json.encode(message.payload)])
end

pub fn read_notification(pool :: PoolHandle, project :: NotificationProject, key :: String) -> Json!String do
  scoped_query(pool, project, "SELECT public.notification_outbox_read($1::bigint, $2)::text AS receipt", [key])
end

pub fn claim_notification(pool :: PoolHandle, project :: NotificationProject) -> Json!String do
  scoped_query(pool, project, "SELECT public.notification_outbox_claim($1::bigint)::text AS receipt", [])
end

pub fn claim_email_notification(pool :: PoolHandle, project :: NotificationProject) -> Json!String do
  scoped_query(pool, project, "SELECT public.notification_outbox_claim_email($1::bigint)::text AS receipt", [])
end

pub fn email_notification_due(pool :: PoolHandle, project :: NotificationProject) -> Bool!String do
  let receipt = scoped_query(pool, project, "SELECT public.notification_outbox_email_due($1::bigint)::text AS receipt", [])?
  Json.as_bool(Json.object_get(receipt, "due")?)
end

pub fn authorize_notification(pool :: PoolHandle, project :: NotificationProject, lease :: NotificationLease) -> Json!String do
  scoped_query(pool, project,
    "SELECT public.notification_outbox_authorize($1::bigint, $2, $3::uuid)::text AS receipt",
    [lease.message_key, lease.token])
end

pub fn finish_notification(pool :: PoolHandle, project :: NotificationProject,
  lease :: NotificationLease, outcome :: NotificationOutcome) -> Json!String do
  let (result, retry_after) = case outcome do
    NotificationOutcome.Sent -> ("sent", "")
    NotificationOutcome.Dead -> ("dead", "")
    NotificationOutcome.Retry -> ("retry", "")
    NotificationOutcome.SlackRetryAfter(seconds) -> ("retry", "#{seconds}")
  end
  scoped_query(pool, project, """
    SELECT public.notification_outbox_finish($1::bigint, $2, $3::uuid, $4, nullif($5, '')::integer)::text AS receipt
    """, [lease.message_key, lease.token, result, retry_after])
end
