from Catalog.StorageHistory import field_type
from DashboardReferences import DashboardEvent, DashboardField, DashboardRegistry
from QueryRelation import ReadFieldType

## Read the reference inventory in the caller's scoped transaction.
pub fn read_scoped_dashboard_registry(conn :: borrow PgConn, project :: Int) -> DashboardRegistry!String do
  let id = "#{project}"
  let scopes = Pg.query(conn, "SELECT public.event_visibility_project()::text AS project_id", [])?
  let allowed = case scopes do
    [row] -> Map.get(row, "project_id") == id
    _ -> false
  end
  if !allowed do
    return Err("registry is unavailable for the authorized project")
  end
  let events = Pg.query(conn,
    """
    SELECT e.id, e.storage_id::text, actor.entity_id AS actor, account.entity_id AS account
    FROM public.registry_event_types e
    LEFT JOIN public.registry_fields actor ON (actor.project_id, actor.event_type_id) = (e.project_id, e.id)
      AND actor.slot = 'actor' AND actor.retired_at IS NULL
    LEFT JOIN public.registry_fields account ON (account.project_id, account.event_type_id) = (e.project_id, e.id)
      AND account.slot = 'account' AND account.retired_at IS NULL
    WHERE e.project_id = $1::bigint
    """,
    [id])?
  let fields = Pg.query(conn,
    """
    SELECT id, event_type_id, field_type, (retired_at IS NOT NULL)::text AS retired
    FROM public.registry_fields WHERE project_id = $1::bigint
    """,
    [id])?
  let entities = Pg.query(conn,
    "SELECT id FROM public.registry_entities WHERE project_id = $1::bigint",
    [id])?
  let event_entries = for row in events do
    let actor_entity = Map.get(row, "actor")
    let account_entity = Map.get(row, "account")
    let roles = List.filter([("actor", actor_entity), ("account", account_entity)],
      fn((_, entity)) -> entity != "" end)
    let storage_id = U64.parse(Map.get(row, "storage_id"))?
    let event = DashboardEvent {
      storage_id: storage_id,
      retired: false,
      entity_roles: Map.from_list(roles)
    }
    let entry = (Map.get(row, "id"), event)
    entry
  end
  let field_entries = for row in fields do
    let field = DashboardField {
      event_id: Map.get(row, "event_type_id"),
      field_type: field_type(Map.get(row, "field_type"))?,
      retired: Map.get(row, "retired") == "true"
    }
    let entry = (Map.get(row, "id"), field)
    entry
  end
  Ok(DashboardRegistry {
    project_id: project,
    events: Map.from_list(event_entries),
    fields: Map.from_list(field_entries),
    entities: Set.from_list(List.map(entities, fn row -> Map.get(row, "id") end))
  })
end

## Read the current reference inventory for a project already authorized by the caller.
## The compiler still resolves parser-era storage slots when it builds each query.
pub fn read_dashboard_registry(pool :: PoolHandle,
  org_id :: String,
  project :: Int) -> DashboardRegistry!String do
  if project < 1 || project > 4_294_967_295 do
    return Err("registry requires a positive UInt32 project")
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let _ = Pg.query(conn,
      "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org_id, "#{project}"])?
    read_scoped_dashboard_registry(conn, project)
  end)
end
