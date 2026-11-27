from AlertEmailDrain import AlertEmailConfig, drain_alert_email
from NotificationOutbox import NotificationProject
from Postmark import Postmark

fn fixture() -> Json!String do
  let endpoint = Env.get("DRAIN_TEST_ENDPOINT", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\/email\z/, endpoint) do
    return Err("the fixture requires a loopback endpoint")
  end
  let pool = Pool.open(Env.get("DRAIN_TEST_DATABASE", ""), 1, 1, 5000)?
  let result = drain_alert_email(pool,
    NotificationProject { project_id: 1, org_id: Env.get("DRAIN_TEST_ORG", "") },
    AlertEmailConfig {
      provider: Postmark { endpoint: endpoint, server_token: "synthetic-drain-token", sender: "alerts@example.test" },
      app_origin: Env.get("DRAIN_TEST_APP_ORIGIN", "https://app.example.test")
    })
  Pool.close(pool)
  result
end

fn main() do
  case fixture() do
    Ok(receipt) -> println(Json.encode(receipt))
    Err(_) -> println(Json.encode(json { status: "fixture_error" }))
  end
end
