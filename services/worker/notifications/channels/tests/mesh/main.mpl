from NotificationChannels import (
  ProjectChannelId,
  ProjectChannelTarget,
  ChannelSeverity,
  ChannelSetup,
  ChannelSelection,
  ChannelLookup,
  channel_transport_name,
  parse_channel_transport,
  list_notification_channels,
  create_notification_channel,
  set_notification_channel_enabled,
  set_notification_channel_defaults,
  select_notification_channels,
  lookup_notification_channel
)
from NotificationOutbox import NotificationMessage, enqueue_notification

fn channel_id(value :: String) -> ProjectChannelId do
  ProjectChannelId { value: value }
end

fn targets_json(values :: List<ProjectChannelTarget>) -> Json!String do
  let encoded = List.map(values,
    fn(target) -> Json.encode(json {
      channel_id: target.channel_id.value,
      transport: channel_transport_name(target.transport)
    }) end)
  Json.parse("[" <> String.join(encoded, ",") <> "]")
end

fn run(conn :: borrow PgConn, project :: Int) -> Json!String do
  let command = Env.get("CHANNEL_COMMAND", "")
  let id = channel_id(Env.get("CHANNEL_ID", ""))
  let ids_text = Env.get("CHANNEL_IDS", "")
  let ids = if ids_text == "" do
    []
  else
    List.map(String.split(ids_text, ","), channel_id)
  end
  let severity = case Env.get("CHANNEL_SEVERITY", "warning") do
    "info" -> ChannelSeverity.Info
    "critical" -> ChannelSeverity.Critical
    _ -> ChannelSeverity.Warning
  end
  let transport_text = Env.get("CHANNEL_TRANSPORT", "email")
  case command do
    "create" ->
      let setup = case transport_text do
        "slack" -> ChannelSetup.SlackPending
        "webhook" -> ChannelSetup.WebhookPending
        _ -> ChannelSetup.EmailAddress(Env.get("CHANNEL_EMAIL", ""))
      end
      create_notification_channel(conn, project, id, setup)
    "list" -> list_notification_channels(conn, project)
    "enable" ->
      set_notification_channel_enabled(conn,
        project,
        id,
        Env.get("CHANNEL_ENABLE", "true") == "true")
    "defaults" -> set_notification_channel_defaults(conn, project, severity, ids)
    "lookup" ->
      let transport = parse_channel_transport(transport_text)?
      let target = ProjectChannelTarget { channel_id: id, transport: transport }
      case lookup_notification_channel(conn, project, target)? do
        ChannelLookup.EmailRecipient(email) -> Ok(json { status: "active", recipient: email })
        ChannelLookup.ChannelUnavailable(status) -> Ok(json { status: status })
      end
    _ ->
      case select_notification_channels(conn, project, severity, ids)? do
        ChannelSelection.SelectionDenied(status) -> Ok(json { status: status })
        ChannelSelection.Selected(targets) ->
          if command == "enqueue" do
            case targets do
              [target] -> enqueue_notification(conn,
                project,
                NotificationMessage {
                  source_id: "10800000-0000-0000-0000-000000000001",
                  channel_id: target.channel_id.value,
                  transport: channel_transport_name(target.transport),
                  kind: "test",
                  sequence: 1,
                  payload: json { test: true }
                })
              _ -> Err("fixture needs exactly one target")
            end
          else
            let rows = targets_json(targets)?
            Ok(json { status: "selected", targets: rows })
          end
      end
  end
end

fn fixture() -> Json!String do
  let project = Option.ok_or(String.to_int(Env.get("CHANNEL_PROJECT", "")), "missing project")?
  let pool = Pool.open(Env.get("CHANNEL_DATABASE", ""), 1, 1, 5000)?
  let result = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.query(conn,
        """
      SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true),
             set_config('bind.user_id', $3, true)
    """,
        [
          Env.get("CHANNEL_ORG", ""),
          Env.get("CHANNEL_PROJECT_SCOPE", "#{project}"),
          Env.get("CHANNEL_ACTOR", "")
        ])?
      run(conn, project)
    end)
  Pool.close(pool)
  result
end

fn main() do
  case fixture() do
    Ok(result) -> println(Json.encode(result))
    Err(reason) -> println(Json.encode(json { fixture_error: reason }))
  end
end
