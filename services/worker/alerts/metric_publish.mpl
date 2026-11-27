from AlertTypes import Commit, MessageMode
from MetricStore import (
  IncidentNotice,
  MetricAttempt,
  MetricCommitResult,
  MetricInstance,
  write_metric_attempt
)
from NotificationChannels import (
  ChannelSelection,
  ChannelSeverity,
  ProjectChannelId,
  ProjectChannelTarget,
  channel_transport_name,
  select_notification_channels
)
from NotificationOutbox import NotificationMessage, enqueue_notification

fn targets_for_rule(conn :: borrow PgConn,
  attempt :: MetricAttempt) -> List<ProjectChannelTarget>!String do
  let spec = Json.parse(attempt.spec_json)?
  let severity = case Json.as_string(Json.object_get(spec, "severity")?)? do
    "info" -> ChannelSeverity.Info
    "warning" -> ChannelSeverity.Warning
    "critical" -> ChannelSeverity.Critical
    _ -> return Err("invalid alert severity")
  end
  let explicit = case Json.object_get(spec, "channels") do
    Ok(values) ->
      let count = Json.array_length(values)?
      for index in 0..count do
        ProjectChannelId { value: Json.as_string(Json.array_get(values, index)?)? }
      end
    Err(_) -> []
  end
  case select_notification_channels(conn, attempt.instance.project_id, severity, explicit)? do
    ChannelSelection.Selected(targets) -> Ok(targets)
    ChannelSelection.SelectionDenied(reason) -> Err("alert channel selection was refused: #{reason}")
  end
end

fn enqueue_notice(conn :: borrow PgConn,
  notice :: IncidentNotice,
  targets :: List<ProjectChannelTarget>) -> Unit!String do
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
        channel_id: target.channel_id.value,
        transport: channel_transport_name(target.transport),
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

## Resolve eligible channels under the same project scope as the state write.
pub fn publish_metric_attempt(pool :: PoolHandle,
  attempt :: MetricAttempt,
  commit :: Commit,
  labels :: Json,
  value :: Option<String>) -> MetricCommitResult!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let result = write_metric_attempt(conn, attempt, commit, labels, value)?
      case result do
        MetricCommitResult.Committed(notices) when notices != [] ->
          let targets = targets_for_rule(conn, attempt)?
          for notice in notices do
            enqueue_notice(conn, notice, targets)?
          end
        _ -> []
      end
      Ok(result)
    end)
end
