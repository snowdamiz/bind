from DriftReferences import ReferenceUsers, read_drift_references

fn users(value :: ReferenceUsers) -> Json do
  json { items: value.item_ids, alerts: value.alert_rule_ids }
end

fn run(pool :: PoolHandle, args :: List<String>) -> Json!String do
  let org = List.get(args, 0)
  let project = Option.ok_or(String.to_int(List.get(args, 1)), "invalid fixture project")?
  let references = read_drift_references(pool, org, project, List.get(args, 2), List.drop(args, 3))?
  let fields = for field in references.fields do
    (field.field_id, field.users.item_ids, field.users.alert_rule_ids)
  end
  Ok(json { event: users(references.event), fields: fields,
    severity: references.alert_filters_event_on_severity, deletion_epoch: references.deletion_epoch })
end

fn run_fixture() -> Json!String do
  let pool = Pool.open(Env.get("DRIFT_REFERENCES_PG", ""), 1, 1, 5000)?
  let outcome = run(pool, List.drop(Env.args(), 1))
  Pool.close(pool)
  outcome
end

fn main() do
  case run_fixture() do
    Ok(value) -> println(Json.encode(value))
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
