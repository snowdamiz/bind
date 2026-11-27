from AlertEmailTemplate import render_alert_email
from MagicLink import single_address
from NotificationOutbox import (
  NotificationLease, NotificationOutcome, NotificationProject, claim_email_notification, finish_notification
)
from Postmark import AlertEmailDelivery, Postmark, send_alert_email

pub struct AlertEmailConfig do
  provider :: Postmark
  app_origin :: String
end

fn string_field(value :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(value, key)?)
end

fn query_lease(pool :: PoolHandle, project :: NotificationProject, lease :: NotificationLease,
  statement :: String) -> Json!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [project.org_id, "#{project.project_id}"])?
    let rows = Pg.query(conn, statement, ["#{project.project_id}", lease.message_key, lease.token])?
    case rows do
      [row] -> Json.parse(Map.get(row, "receipt"))
      _ -> Err("missing email drain receipt")
    end
  end)
end

fn finish(pool :: PoolHandle, project :: NotificationProject, lease :: NotificationLease,
  outcome :: NotificationOutcome, reason :: String) -> Json!String do
  let receipt = finish_notification(pool, project, lease, outcome)?
  Ok(json { message_key: lease.message_key, reason: reason, receipt: receipt })
end

fn no_send(pool :: PoolHandle, project :: NotificationProject, lease :: NotificationLease,
  status :: String) -> Json!String do
  case status do
    "scope_denied" -> Ok(json { status: status })
    "project_authority_changed" -> Ok(json { status: status })
    "stale_lease" -> Ok(json { status: status })
    "already_authorized" -> Ok(json { status: status })
    _ -> finish(pool, project, lease, NotificationOutcome.Dead, status)
  end
end

fn send_claimed(pool :: PoolHandle, project :: NotificationProject, config :: AlertEmailConfig,
  claim :: Json) -> Json!String do
  let lease = NotificationLease {
    message_key: string_field(claim, "message_key")?, token: string_field(claim, "lease_token")?
  }
  if string_field(claim, "transport")? != "email" do
    return Err("invalid alert email claim")
  end
  let prepared = query_lease(pool, project, lease,
    "SELECT public.notification_alert_email_prepare($1::bigint, $2, $3::uuid)::text AS receipt")?
  let status = string_field(prepared, "status")?
  if status != "prepared" do
    return no_send(pool, project, lease, status)
  end

  let recipient = string_field(prepared, "recipient")?
  if !single_address(recipient) do
    return finish(pool, project, lease, NotificationOutcome.Dead, "invalid_recipient")
  end
  let content = case render_alert_email(config.app_origin, prepared) do
    Ok(email) -> email
    Err(_) -> return finish(pool, project, lease, NotificationOutcome.Dead, "invalid_content")
  end
  let tag = if string_field(prepared, "kind")? == "test" do
    "test"
  else
    "alert"
  end
  let authorized = query_lease(pool, project, lease,
    "SELECT public.notification_alert_email_authorize($1::bigint, $2, $3::uuid)::text AS receipt")?
  let authorization = string_field(authorized, "status")?
  if authorization != "authorized" do
    return no_send(pool, project, lease, authorization)
  end
  if string_field(authorized, "recipient")? != recipient do
    return finish(pool, project, lease, NotificationOutcome.Retry, "recipient_changed")
  end

  case send_alert_email(config.provider, recipient, content, lease.message_key, tag) do
    AlertEmailDelivery.Accepted -> finish(pool, project, lease, NotificationOutcome.Sent, "provider_accepted")
    AlertEmailDelivery.Retryable -> finish(pool, project, lease, NotificationOutcome.Retry, "provider_retryable")
    AlertEmailDelivery.Rejected -> finish(pool, project, lease, NotificationOutcome.Dead, "provider_rejected")
  end
end

fn drain_one(pool :: PoolHandle, project :: NotificationProject, config :: AlertEmailConfig) -> Json!String do
  let claim = claim_email_notification(pool, project)?
  let status = string_field(claim, "status")?
  if status != "claimed" do
    return Ok(json { status: status })
  end
  send_claimed(pool, project, config, claim)
end

pub fn validate_alert_email_config(config :: AlertEmailConfig) -> Unit!String do
  if Bytes.length(Bytes.from_utf8(config.app_origin)) > 256
    || !Regex.is_match(~r/\Ahttps:\/\/[A-Za-z0-9.-]+(?::[0-9]{1,5})?\z/, config.app_origin) do
    return Err("invalid alert app origin")
  end
  let endpoint = config.provider.endpoint
  if Bytes.length(Bytes.from_utf8(endpoint)) > 512
    || !Regex.is_match(~r/\A(?:https:\/\/[A-Za-z0-9.-]+(?::[0-9]{1,5})?|http:\/\/127\.0\.0\.1:[1-9][0-9]{0,4})\/[A-Za-z0-9._~\/-]*\z/, endpoint)
    || config.provider.server_token == "" || config.provider.sender == "" do
    return Err("invalid alert email provider configuration")
  end
  Ok(())
end

## Claim and process at most one email. Use deployment-owned provider and app configuration.
pub fn drain_alert_email(pool :: PoolHandle, project :: NotificationProject, config :: AlertEmailConfig) -> Json!String do
  validate_alert_email_config(config)?
  case drain_one(pool, project, config) do
    Ok(receipt) -> Ok(receipt)
    Err(_) -> Err("alert email drain failed")
  end
end
