from RecordJson import parse_json_value
from SavedReferences import SavedReferences, item_references, query_references

pub struct ReferenceUsers do
  item_ids :: List<String>
  alert_rule_ids :: List<String>
end

pub struct FieldReferences do
  field_id :: String
  users :: ReferenceUsers
end

pub struct DriftReferences do
  deletion_epoch :: Int
  event :: ReferenceUsers
  fields :: List<FieldReferences>
  alert_filters_event_on_severity :: Bool
end

fn check_scope(conn :: borrow PgConn, project :: String, org_id :: String) -> Int!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [org_id, project])?
  let rows = Pg.query(conn, """
    SELECT authority.epoch FROM public.deletion_read_snapshot($1::bigint) authority
    WHERE authority.decision = 'exclude_records'
      AND row_security_active('public.registry_event_types'::regclass)
      AND row_security_active('public.registry_fields'::regclass)
      AND row_security_active('public.dashboards'::regclass)
      AND row_security_active('public.dashboard_revisions'::regclass)
      AND row_security_active('public.alert_rules'::regclass)
      AND row_security_active('public.alert_rule_versions'::regclass)
    """, [project])?
  case rows do
    [row] -> Option.ok_or(String.to_int(Map.get(row, "epoch")), "invalid drift reference deletion epoch")
    _ -> Err("drift references require matching organization and project scopes under RLS and active deletion authority")
  end
end

fn check_registry(conn :: borrow PgConn, project :: String, event_id :: String,
  field_ids :: List<String>) -> Unit!String do
  let rows = Pg.query(conn, """
    SELECT 1 FROM public.registry_event_types AS event
    WHERE (event.project_id, event.id) = ($1::bigint, $2)
      AND NOT EXISTS (
        SELECT FROM jsonb_array_elements_text($3::jsonb) AS requested(id)
        WHERE NOT EXISTS (
          SELECT FROM public.registry_fields AS field
          WHERE (field.project_id, field.id, field.event_type_id) =
                (event.project_id, requested.id, event.id)
        )
      )
    """, [project, event_id, Json.encode(field_ids)])?
  if List.length(rows) != 1 do
    return Err("drift reference IDs do not identify an event and its fields in the project registry")
  end
  Ok(())
end

fn read_items(conn :: borrow PgConn, project :: String) -> List<(String, SavedReferences)>!String do
  let rows = Pg.query(conn, """
    WITH live AS MATERIALIZED (
      SELECT revision.snapshot -> 'items' AS items
      FROM public.dashboards AS dashboard
      JOIN public.dashboard_revisions AS revision
        ON (revision.project_id, revision.revision) = (dashboard.project_id, dashboard.head_revision)
      WHERE dashboard.project_id = $1::bigint
    ), bounded AS MATERIALIZED (
      SELECT CASE WHEN jsonb_array_length(items) <= 1024 THEN
        CASE WHEN octet_length(items::text) <= 2097152 THEN items END
      END AS items
      FROM live
    )
    SELECT entry.item ->> 'id' AS id, entry.item::text AS item
    FROM bounded
    CROSS JOIN LATERAL jsonb_array_elements(coalesce(bounded.items, '[null]'::jsonb)) AS entry(item)
    ORDER BY (entry.item ->> 'id') COLLATE "C"
    """, [project])?
  let items = for row in rows do
    let raw = Map.get(row, "item")
    if raw == "null" do
      return Err("drift reference dashboard scan exceeds its budget or contains a null item")
    end
    let id = Map.get(row, "id")
    if !Regex.is_match(~r/\Aitm_[A-Za-z0-9]{4,64}\z/, id) do
      return Err("invalid item ID in the live dashboard revision")
    end
    (id, item_references(parse_json_value(raw)?))
  end
  let ids = List.map(items, fn ((id, _)) -> id end)
  if Set.size(Set.from_list(ids)) != List.length(ids) do
    return Err("duplicate item ID in the live dashboard revision")
  end
  Ok(items)
end

fn read_alerts(conn :: borrow PgConn, project :: String) -> List<(String, SavedReferences)>!String do
  let rows = Pg.query(conn, """
    SELECT rule.id, CASE WHEN octet_length((version.spec -> 'query')::text) <= 65536
                            OR version.spec -> 'query' IS NULL
                         THEN coalesce(version.spec -> 'query', 'null'::jsonb)::text END AS query
    FROM public.alert_rules AS rule
    JOIN public.alert_rule_versions AS version
      ON (version.project_id, version.rule_id, version.version) =
         (rule.project_id, rule.id, rule.head_version)
    WHERE rule.project_id = $1::bigint AND version.spec -> 'enabled' = 'true'::jsonb
    ORDER BY rule.id
    LIMIT 101
    """, [project])?
  if List.length(rows) > 100 do
    return Err("drift reference enabled alert scan exceeds 100 rules")
  end
  let alerts = for row in rows do
    let raw = Map.get(row, "query")
    if raw == "" do
      return Err("drift reference alert query exceeds 64 KiB")
    end
    (Map.get(row, "id"), query_references(parse_json_value(raw)?))
  end
  Ok(alerts)
end

fn matching_ids(saved :: List<(String, SavedReferences)>,
  matches :: Fun(SavedReferences) -> Bool) -> List<String> do
  let selected = List.filter(saved, fn ((_, refs)) -> matches(refs) end)
  List.map(selected, fn ((id, _)) -> id end)
end

## Pass the organization and project from trusted job authority and the base registry IDs
## from call-site resolution. An error means impact is unknown.
pub fn read_drift_references(pool :: PoolHandle, org_id :: String, project_id :: Int,
  event_id :: String, field_ids :: List<String>) -> DriftReferences!String do
  if project_id < 1 || project_id > 4294967295 do
    return Err("drift reference project must be a positive UInt32")
  end
  if List.length(field_ids) > 256 || Set.size(Set.from_list(field_ids)) != List.length(field_ids) do
    return Err("drift reference lookup requires at most 256 distinct field IDs")
  end
  let project = "#{project_id}"
  Repo.transaction(pool, fn (conn :: borrow PgConn) do
    let deletion_epoch = check_scope(conn, project, org_id)?
    check_registry(conn, project, event_id, field_ids)?
    let items = read_items(conn, project)?
    let alerts = read_alerts(conn, project)?
    let uses_event = fn refs -> List.contains(refs.events, event_id) end
    let fields = for field_id in field_ids do
      let uses_field = fn refs -> List.contains(refs.fields, field_id) end
      FieldReferences {
        field_id: field_id,
        users: ReferenceUsers { item_ids: matching_ids(items, uses_field),
          alert_rule_ids: matching_ids(alerts, uses_field) }
      }
    end
    Ok(DriftReferences {
      deletion_epoch: deletion_epoch,
      event: ReferenceUsers { item_ids: matching_ids(items, uses_event),
        alert_rule_ids: matching_ids(alerts, uses_event) },
      fields: fields,
      alert_filters_event_on_severity: List.any(alerts, fn ((_, refs)) ->
        uses_event(refs) && refs.filters_severity end)
    })
  end)
end
