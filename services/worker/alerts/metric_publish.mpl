from AlertTypes import Commit, MessageMode
from MetricStore import IncidentNotice, MetricAttempt, MetricCommitResult, write_metric_attempt
from NotificationOutbox import NotificationMessage, enqueue_notification

pub type NotificationTransport do
  Email
  Slack
  Webhook
end

pub struct NotificationTarget do
  id :: String
  transport :: NotificationTransport
end

fn wire_transport(transport :: NotificationTransport) -> String do
  case transport do
    Email -> "email"
    Slack -> "slack"
    Webhook -> "webhook"
  end
end

fn enqueue_notice(conn :: borrow PgConn,
  notice :: IncidentNotice,
  targets :: List<NotificationTarget>) -> Unit!String do
  if notice.mode == MessageMode.HourlyDigest && targets != [] do
    return Err("hourly alert digest writer is unavailable")
  end
  let payload = Json.parse(json {
    incident_id: notice.incident_id,
    event_sequence: "#{notice.sequence}",
    kind: notice.kind
  })?
  for target in targets do
    let receipt = enqueue_notification(conn,
      notice.project_id,
      NotificationMessage {
        source_id: notice.incident_id,
        channel_id: target.id,
        transport: wire_transport(target.transport),
        kind: notice.kind,
        sequence: notice.sequence,
        payload: payload
      })?
    let status = Json.as_string(Json.object_get(receipt, "status")?)?
    if status != "enqueued" && status != "duplicate" do
      return Err("alert notification enqueue was refused: #{status}")
    end
  end
  Ok(())
end

## Supply the channels resolved for this project and rule. An empty list means
## no eligible destinations. An unavailable lookup must abort before this call.
pub fn publish_metric_attempt(pool :: PoolHandle,
  attempt :: MetricAttempt,
  commit :: Commit,
  labels :: Json,
  value :: Option<String>,
  targets :: List<NotificationTarget>) -> MetricCommitResult!String do
  let ordered = List.sort(targets,
    fn left, right -> if left.id < right.id do
      -1
    else if left.id == right.id do
      0
    else
      1
    end end)
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let result = write_metric_attempt(conn, attempt, commit, labels, value)?
      case result do
        MetricCommitResult.Committed(notices) ->
          for notice in notices do
            enqueue_notice(conn, notice, ordered)?
          end
        _ -> []
      end
      Ok(result)
    end)
end
