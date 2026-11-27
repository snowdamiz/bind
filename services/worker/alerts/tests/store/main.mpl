from AlertEvaluator import evaluate_metric
from AlertTypes import Decision, MetricObservation, MetricPlan, WorkerError
from MetricPublish import NotificationTarget, NotificationTransport, publish_metric_attempt
from MetricRule import MetricRuleSource
from MetricStore import (
  MetricAttempt,
  MetricCommitResult,
  MetricInstance,
  plan_metric_attempt,
  start_metric_attempt
)

fn wait_to_commit(ready :: String, release :: String) -> Unit!String do
  let _ = File.write(ready, "ready")?
  for _ in 0..200 do
    case File.read(release) do
      Ok(_) -> return Ok(())
      Err(_) -> Timer.sleep(25)
    end
  end
  Err("timed out waiting for fixture release")
end

fn evaluate(pool :: PoolHandle,
  attempt :: MetricAttempt,
  value :: String,
  mode :: String) -> String!String do
  let (source, plan) = plan_metric_attempt(attempt)?
  let commit = case plan do
    MetricPlan.SkipMetric -> return Ok("skipped")
    MetricPlan.HoldMetric(hold) -> hold
    MetricPlan.ReadMetric(read) ->
      let observation = if value == "timeout" do
        Err(WorkerError.Timeout)
      else
        let numeric = Option.ok_or(String.to_float(value), "invalid fixture value")?
        Ok(MetricObservation.Scalar(numeric))
      end
      case evaluate_metric(source.rule, attempt.state, read, observation) do
        Decision.NoChange -> return Ok("skipped")
        Decision.Apply(commit) -> commit
      end
  end
  if mode == "race" do
    wait_to_commit(Env.get("ALERT_FIXTURE_READY", ""), Env.get("ALERT_FIXTURE_RELEASE", ""))?
  end
  let labels = Json.parse("{\"service\":\"checkout\"}")?
  let sample = if value == "timeout" do
    None
  else
    Some(value)
  end
  let email = NotificationTarget { id: "fixture-email", transport: NotificationTransport.Email }
  let targets = if mode == "rollback" do
    [email, NotificationTarget { id: "zzz-invalid ", transport: NotificationTransport.Slack }]
  else
    [email]
  end
  case publish_metric_attempt(pool, attempt, commit, labels, sample, targets)? do
    MetricCommitResult.Superseded -> Ok("superseded")
    MetricCommitResult.AuthorityChanged -> Ok("authority_changed")
    MetricCommitResult.Committed(notices) -> Ok("committed #{List.length(notices)}")
  end
end

fn run(pool :: PoolHandle, args :: List<String>) -> String!String do
  let project = Option.ok_or(String.to_int(List.get(args, 0)), "invalid fixture project")?
  let now = Option.ok_or(String.to_int(List.get(args, 3)), "invalid fixture time")?
  let shard = Option.ok_or(String.to_int(List.get(args, 6)), "invalid fixture shard")?
  let instance = MetricInstance {
    project_id: project,
    org_id: List.get(args, 1),
    rule_id: "alr_checkout",
    instance_key: List.get(args, 2)
  }
  case start_metric_attempt(pool, instance, shard)? do
    None -> Ok("unavailable")
    Some(attempt) -> evaluate(pool, %{attempt | now_ns: now}, List.get(args, 4), List.get(args, 5))
  end
end

fn main() do
  let result = case Pool.open(Env.get("ALERT_FIXTURE_PG", ""), 1, 1, 5000) do
    Ok(pool) -> run(pool, List.drop(Env.args(), 1))
    Err(error) -> Err(error)
  end
  case result do
    Ok(value) -> println(value)
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
