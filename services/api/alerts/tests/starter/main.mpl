from Alerts.Spec import decode_rule
from MetricRule import decode_metric_rule
from RecordJson import parse_json_value

fn check_rule(row :: Map<String, String>) -> String!String do
  let id = Map.get(row, "id")
  let raw = Map.get(row, "spec")
  let value = parse_json_value(raw)?
  let now = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  let rule = decode_rule(value, id, now, "system")?
  let _ = decode_metric_rule(raw)?
  case decode_rule(value, id, now, "user") do
    Ok(_) -> Err("user creation accepted a system origin")
    Err(_) -> Ok(rule.document)
  end
end

fn read_starters(conn :: borrow PgConn) -> List<String>!String do
  let _ = Pg.execute(conn, """
    SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000001'
    """, [])?
  let _ = Pg.execute(conn, "SET LOCAL bind.project_id = '1'", [])?
  let rows = Pg.query(conn, """
    SELECT rule_id AS id, spec::text AS spec FROM public.alert_rule_versions
    WHERE version = 1 AND spec #>> '{ownership,origin}' = 'system'
    ORDER BY spec->>'type'
    """, [])?
  let documents = for row in rows do
    check_rule(row)?
  end
  Ok(documents)
end

fn main() do
  case Pool.open(Env.get("ALERT_STARTER_FIXTURE_PG", ""), 1, 1, 5000) do
    Ok(pool) ->
      let result = Repo.transaction(pool, read_starters)
      Pool.close(pool)
      case result do
        Ok(documents) -> println(String.join(documents, "\n"))
        Err(error) ->
          println(error)
          Process.exit(1)
      end
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
