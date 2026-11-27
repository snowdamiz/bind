from AlertEvaluator import plan_metric
from AlertTypes import Commit, Effect, InstanceState, MessageMode, MetricPlan, Phase, Progress
from MetricRule import MetricRuleSource, decode_metric_rule
from MetricSnapshot import decode_metric_snapshot, encode_metric_snapshot

pub struct MetricInstance do
  org_id :: String
  project_id :: Int
  rule_id :: String
  instance_key :: String
end

pub struct MetricAttempt do
  instance :: MetricInstance
  version :: Int
  deletion_epoch :: Int
  excluded_records_json :: String
  attempt :: Int
  now_ns :: Int
  watermark_ns :: Option<Int>
  spec_json :: String
  state :: InstanceState
end

pub struct IncidentNotice do
  project_id :: Int
  incident_id :: String
  sequence :: Int
  kind :: String
  mode :: MessageMode
  quota_level :: Option<Int>
end

pub type MetricCommitResult do
  Committed(List<IncidentNotice>)
  Superseded
  AuthorityChanged
end

fn scope(conn :: borrow PgConn, instance :: MetricInstance) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [instance.org_id, "#{instance.project_id}"])?
  Ok(())
end

fn integer(row :: Map<String, String>, key :: String) -> Int!String do
  Option.ok_or(String.to_int(Map.get(row, key)), "invalid alert attempt #{key}")
end

fn optional_integer(row :: Map<String, String>, key :: String) -> Option<Int>!String do
  if Map.get(row, key) == "" do
    Ok(None)
  else
    Ok(Some(integer(row, key)?))
  end
end

## The caller supplies shard placement from the trusted job configuration.
## Start reads the exact rule head, deletion exclusions and durable state in one snapshot.
pub fn start_metric_attempt(pool :: PoolHandle,
  instance :: MetricInstance,
  shard_id :: Int) -> Option<MetricAttempt>!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      scope(conn, instance)?
      let rows = Pg.query(conn,
        """
        SELECT rule.head_version AS version, deletion.epoch, deletion.rec_seqs::text AS rec_seqs,
          version.spec::text AS spec, nextval('public.alert_metric_attempt_seq') AS attempt,
          (extract(epoch FROM statement_timestamp()) * 1000000000)::bigint AS now_ns,
          coalesce(nullif(shard.watermark_ns, 0)::text, '') AS watermark_ns,
          coalesce(state.last_attempt::text, '') AS last_attempt,
          coalesce(state.evaluated_through::text, '') AS evaluated_through,
          coalesce(state.snapshot::text, '') AS snapshot
        FROM public.alert_rules AS rule
        JOIN public.alert_rule_versions AS version ON (version.project_id, version.rule_id, version.version)
          = (rule.project_id, rule.id, rule.head_version)
        JOIN public.deletion_read_snapshot($1::bigint) AS deletion ON deletion.decision = 'exclude_records'
        LEFT JOIN public.loader_shards AS shard ON shard.shard_id = $4::integer
        LEFT JOIN public.alert_metric_instances AS state
          ON (state.project_id, state.rule_id, state.rule_version, state.instance_key)
          = (rule.project_id, rule.id, rule.head_version, $3::text)
        WHERE (rule.project_id, rule.id) = ($1::bigint, $2::text)
          AND version.spec->'enabled' = 'true'::jsonb
          AND version.spec->>'type' IN ('threshold', 'change', 'anomaly', 'absence', 'ingestion_stopped', 'quota')
        """,
        ["#{instance.project_id}", instance.rule_id, instance.instance_key, "#{shard_id}"])?
      case rows do
        [] -> Ok(None)
        row :: [] ->
          let state = decode_metric_snapshot(Map.get(row, "snapshot"),
            optional_integer(row, "last_attempt")?,
            optional_integer(row, "evaluated_through")?)?
          Ok(Some(MetricAttempt {
            instance: instance,
            version: integer(row, "version")?,
            deletion_epoch: integer(row, "epoch")?,
            excluded_records_json: Map.get(row, "rec_seqs"),
            attempt: integer(row, "attempt")?,
            now_ns: integer(row, "now_ns")?,
            watermark_ns: optional_integer(row, "watermark_ns")?,
            spec_json: Map.get(row, "spec"),
            state: state
          }))
        _ -> Err("ambiguous alert instance authority")
      end
    end)
end

fn decimal(value :: Option<Int>) -> String do
  Option.unwrap_or(Option.map(value, fn number -> String.from(number) end), "")
end

pub fn plan_metric_attempt(attempt :: MetricAttempt) -> (MetricRuleSource, MetricPlan)!String do
  let source = decode_metric_rule(attempt.spec_json)?
  let plan = plan_metric(source.rule,
    attempt.state,
    attempt.attempt,
    attempt.now_ns,
    attempt.watermark_ns)
  case (plan, attempt.state.evaluated_through) do
    (MetricPlan.ReadMetric(read), Some(horizon)) when read.current.until_ns - horizon < source.every_ns ->
      Ok((source, MetricPlan.SkipMetric))
    _ -> Ok((source, plan))
  end
end

fn observe(conn :: borrow PgConn,
  attempt :: MetricAttempt,
  horizon :: Int,
  observation :: String,
  value :: Option<String>,
  labels :: Json,
  notice :: Option<(MessageMode, Option<Int>)>) -> Option<IncidentNotice>!String do
  let instance = attempt.instance
  let rows = Pg.query(conn,
    """
    WITH receipt AS MATERIALIZED (
      SELECT public.alert_observe_incident($1::bigint, $2::text, $3::bigint, $4::bigint,
        $5::text, timestamptz 'epoch' + ($6::bigint / 1000000000) * interval '1 second',
        $7::text, nullif($8::text, '')::numeric, $9::jsonb) AS result
    )
    SELECT result->>'status' AS status, result->>'disposition' AS disposition,
      coalesce(result->>'incident_id', '') AS incident_id, coalesce(result->>'event_sequence', '') AS sequence
    FROM receipt
    """,
    [
      "#{instance.project_id}",
      instance.rule_id,
      "#{attempt.version}",
      "#{attempt.deletion_epoch}",
      instance.instance_key,
      "#{horizon}",
      observation,
      Option.unwrap_or(value, ""),
      Json.encode(labels)
    ])?
  case rows do
    [row] ->
      let status = Map.get(row, "status")
      let disposition = Map.get(row, "disposition")
      case (status, notice) do
        ("applied", Some((mode, level))) when disposition == "firing"
          || disposition == "resolved" ->
          Ok(Some(IncidentNotice {
            project_id: instance.project_id,
            incident_id: Map.get(row, "incident_id"),
            sequence: integer(row, "sequence")?,
            kind: disposition,
            mode: mode,
            quota_level: level
          }))
        ("applied", _) -> Ok(None)
        ("no_event", None) -> Ok(None)
        _ -> Err("alert incident observation was refused: #{status}")
      end
    _ -> Err("missing incident observation receipt")
  end
end

fn apply_effects(conn :: borrow PgConn,
  attempt :: MetricAttempt,
  horizon :: Int,
  commit :: Commit,
  labels :: Json,
  value :: Option<String>) -> List<IncidentNotice>!String do
  let notices = for effect in commit.effects do
    case effect do
      Effect.Fired(mode, level) -> observe(conn,
        attempt,
        horizon,
        "firing",
        value,
        labels,
        Some((mode, level)))?
      Effect.Reopened(mode, level) -> observe(conn,
        attempt,
        horizon,
        "firing",
        value,
        labels,
        Some((mode, level)))?
      Effect.Recovered(mode) -> observe(conn,
        attempt,
        horizon,
        "resolved",
        value,
        labels,
        Some((mode, None)))?
      Effect.Closed -> None # Recovery already closed the persisted incident.
      Effect.QuotaEscalated(_, _) -> return Err("incident quota escalation is not available")
    end
  end
  case (commit.effects, commit.next.phase, value) do
    ([], Phase.Firing(_, _), Some(_)) ->
      let _ = observe(conn, attempt, horizon, "sample", value, labels, None)?
      Ok([])
    _ -> Ok(List.flat_map(notices,
      fn notice -> case notice do
        Some(value) -> [value]
        None -> []
      end end))
  end
end

## Call inside a transaction and enqueue the returned notices before committing.
## Roll back on any incident or outbox error.
pub fn write_metric_attempt(conn :: borrow PgConn,
  attempt :: MetricAttempt,
  commit :: Commit,
  labels :: Json,
  value :: Option<String>) -> MetricCommitResult!String do
  let horizon = case commit.progress do
    Progress.MetricThrough(value) -> Some(value)
    Progress.StatusOnly when commit.effects == [] -> None
    _ -> return Err("invalid metric progress")
  end
  let next_horizon = case horizon do
    None -> attempt.state.evaluated_through
    Some(_) -> horizon
  end
  if commit.expected_attempt != attempt.state.last_attempt
    || commit.next.last_attempt != Some(attempt.attempt)
    || commit.next.event_position != None
    || commit.next.evaluated_through != next_horizon do
    return Err("metric proposal must match the attempt snapshot and horizon")
  end
  let instance = attempt.instance
  scope(conn, instance)?
  let rows = Pg.query(conn,
    """
    SELECT public.alert_commit_metric_instance($1::bigint, $2::text, $3::bigint, $4::bigint, $5::text,
      nullif($6::text, '')::bigint, $7::bigint, nullif($8::text, '')::bigint, $9::jsonb) AS status
    """,
    [
      "#{instance.project_id}",
      instance.rule_id,
      "#{attempt.version}",
      "#{attempt.deletion_epoch}",
      instance.instance_key,
      decimal(commit.expected_attempt),
      "#{attempt.attempt}",
      decimal(horizon),
      encode_metric_snapshot(commit.next)
    ])?
  case rows do
    [row] ->
      case Map.get(row, "status") do
        "superseded" -> Ok(MetricCommitResult.Superseded)
        "authority_changed" -> Ok(MetricCommitResult.AuthorityChanged)
        "committed" ->
          let notices = case horizon do
            Some(at) -> apply_effects(conn, attempt, at, commit, labels, value)?
            None -> []
          end
          Ok(MetricCommitResult.Committed(notices))
        _ -> Err("invalid metric commit status")
      end
    _ -> Err("missing metric commit receipt")
  end
end
