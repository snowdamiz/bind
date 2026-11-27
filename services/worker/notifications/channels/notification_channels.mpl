pub struct ProjectChannelId do
  value :: String
end

pub type ChannelTransport do
  Email
  Slack
  Webhook
end

pub struct ProjectChannelTarget do
  channel_id :: ProjectChannelId
  transport :: ChannelTransport
end

pub type ChannelSeverity do
  Info
  Warning
  Critical
end

pub type ChannelSetup do
  EmailAddress(String)
  SlackPending
  WebhookPending
end

pub type ChannelSelection do
  Selected(List<ProjectChannelTarget>)
  SelectionDenied(String)
end

pub type ChannelLookup do
  EmailRecipient(String)
  ChannelUnavailable(String)
end

pub fn channel_transport_name(transport :: ChannelTransport) -> String do
  case transport do
    ChannelTransport.Email -> "email"
    ChannelTransport.Slack -> "slack"
    ChannelTransport.Webhook -> "webhook"
  end
end

pub fn parse_channel_transport(name :: String) -> ChannelTransport!String do
  case name do
    "email" -> Ok(ChannelTransport.Email)
    "slack" -> Ok(ChannelTransport.Slack)
    "webhook" -> Ok(ChannelTransport.Webhook)
    _ -> Err("invalid channel transport")
  end
end

fn severity_name(severity :: ChannelSeverity) -> String do
  case severity do
    ChannelSeverity.Info -> "info"
    ChannelSeverity.Warning -> "warning"
    ChannelSeverity.Critical -> "critical"
  end
end

fn encode_ids(ids :: List<ProjectChannelId>) -> String do
  "[" <> String.join(List.map(ids, fn(id) -> Json.encode_string(id.value) end), ",") <> "]"
end

fn receipt(conn :: borrow PgConn, sql :: String, args :: List<String>) -> Json!String do
  let rows = Pg.query(conn, sql, args)?
  case rows do
    [row] -> Json.parse(Map.get(row, "receipt"))
    _ -> Err("notification channels did not return a receipt")
  end
end

# API callers set organization, project, and authenticated user scope in the transaction.
pub fn list_notification_channels(conn :: borrow PgConn, project_id :: Int) -> Json!String do
  receipt(conn,
    "SELECT public.notification_channel_list($1::bigint)::text AS receipt",
    ["#{project_id}"])
end

pub fn create_notification_channel(conn :: borrow PgConn,
  project_id :: Int,
  channel :: ProjectChannelId,
  setup :: ChannelSetup) -> Json!String do
  let (transport, address) = case setup do
    ChannelSetup.EmailAddress(email) -> ("email", email)
    ChannelSetup.SlackPending -> ("slack", "")
    ChannelSetup.WebhookPending -> ("webhook", "")
  end
  receipt(conn,
    """
    SELECT public.notification_channel_create(
      $1::bigint, $2, $3, CASE WHEN $3 = 'email' THEN $4::text END)::text AS receipt
  """,
    ["#{project_id}", channel.value, transport, address])
end

pub fn set_notification_channel_enabled(conn :: borrow PgConn,
  project_id :: Int,
  channel :: ProjectChannelId,
  enabled :: Bool) -> Json!String do
  let value = if enabled do
    "true"
  else
    "false"
  end
  receipt(conn,
    "SELECT public.notification_channel_set_enabled($1::bigint, $2, $3::boolean)::text AS receipt",
    ["#{project_id}", channel.value, value])
end

pub fn set_notification_channel_defaults(conn :: borrow PgConn,
  project_id :: Int,
  severity :: ChannelSeverity,
  channels :: List<ProjectChannelId>) -> Json!String do
  receipt(conn,
    "SELECT public.notification_channel_set_defaults($1::bigint, $2, $3::jsonb)::text AS receipt",
    ["#{project_id}", severity_name(severity), encode_ids(channels)])
end

fn target_from_json(value :: Json) -> ProjectChannelTarget!String do
  let id = Json.as_string(Json.object_get(value, "channel_id")?)?
  let transport = parse_channel_transport(Json.as_string(Json.object_get(value, "transport")?)?)?
  Ok(ProjectChannelTarget { channel_id: ProjectChannelId { value: id }, transport: transport })
end

# The worker selects targets on the evaluator's scoped transaction before outbox enqueue.
pub fn select_notification_channels(conn :: borrow PgConn,
  project_id :: Int,
  severity :: ChannelSeverity,
  explicit :: List<ProjectChannelId>) -> ChannelSelection!String do
  let result = receipt(conn,
    "SELECT public.notification_channel_select($1::bigint, $2, $3::jsonb)::text AS receipt",
    ["#{project_id}", severity_name(severity), encode_ids(explicit)])?
  let status = Json.as_string(Json.object_get(result, "status")?)?
  if status != "selected" do
    return Ok(ChannelSelection.SelectionDenied(status))
  end
  let values = Json.object_get(result, "targets")?
  let count = Json.array_length(values)?
  let targets = for index in 0..count do
    target_from_json(Json.array_get(values, index)?)?
  end
  Ok(ChannelSelection.Selected(targets))
end

# Only the trusted drain resolves a claimed target into an actual destination.
pub fn lookup_notification_channel(conn :: borrow PgConn,
  project_id :: Int,
  target :: ProjectChannelTarget) -> ChannelLookup!String do
  let result = receipt(conn,
    "SELECT public.notification_channel_lookup($1::bigint, $2, $3)::text AS receipt",
    ["#{project_id}", target.channel_id.value, channel_transport_name(target.transport)])?
  let status = Json.as_string(Json.object_get(result, "status")?)?
  case (status, target.transport) do
    ("active", ChannelTransport.Email) ->
      Ok(ChannelLookup.EmailRecipient(Json.as_string(Json.object_get(result, "recipient")?)?))
    ("active", _) -> Err("notification channel lookup returned an unsupported destination")
    _ -> Ok(ChannelLookup.ChannelUnavailable(status))
  end
end
