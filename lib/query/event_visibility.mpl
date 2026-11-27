pub struct EventIdentity do
  template_id :: U64
  parser_version :: Int
  generation :: Int
  rec_seq :: U64
end

pub struct PublishedEventMember do
  current :: EventIdentity
  prior :: Option<EventIdentity>
end

pub struct DirtyEventBucket do
  event_id :: U64
  env :: String
  minute_ms :: Int
  revision :: Int
end

pub struct EventVisibilitySnapshot do
  project_id :: Int
  pending :: List<Int>
  published :: List<PublishedEventMember>
  dirty :: List<DirtyEventBucket>
end

pub type EventDeletions do
  ProjectDeleted
  ExcludeRecords(List<U64>)
end

pub struct EventDeletionJournal do
  project_id :: Int
  deletions :: EventDeletions
end

pub struct EventReadPredicate do
  project_id :: Int
  sql :: String
end

struct PendingRow do
  generation :: Int
end deriving(Row)

struct MemberRow do
  template_id :: String
  parser_version :: Int
  generation :: Int
  rec_seq :: String
  old_generation :: Option<Int>
  old_parser_version :: Option<Int>
end deriving(Row)

struct DirtyRow do
  event_id :: String
  env :: String
  minute_ms :: Int
  revision :: Int
end deriving(Row)

fn uint32(value :: Int) -> Bool do
  value >= 0 && value <= 4294967295
end

fn valid_project(project_id :: Int) -> Bool do
  project_id > 0 && uint32(project_id)
end

fn decode_member(fields :: Map<String, String>) -> PublishedEventMember!String do
  let row = MemberRow.from_row(fields)?
  let identity = EventIdentity {
    template_id: U64.parse(row.template_id)?,
    parser_version: row.parser_version,
    generation: row.generation,
    rec_seq: U64.parse(row.rec_seq)?
  }
  let prior = case (row.old_generation, row.old_parser_version) do
    (None, None) -> None
    (Some(generation), Some(version)) ->
      Some(%{identity | generation: generation, parser_version: version})
    _ -> return Err("incomplete prior event identity")
  end
  Ok(PublishedEventMember { current: identity, prior: prior })
end

fn decode_dirty(fields :: Map<String, String>) -> DirtyEventBucket!String do
  let row = DirtyRow.from_row(fields)?
  if Bytes.length(Bytes.from_utf8(row.env)) > 1024 do
    return Err("dirty event environment exceeds 1024 bytes")
  end
  Ok(DirtyEventBucket {
    event_id: U64.parse(row.event_id)?,
    env: row.env,
    minute_ms: row.minute_ms,
    revision: row.revision
  })
end

fn snapshot_rows(conn :: borrow PgConn,
  sql :: String,
  project :: String,
  source :: String) -> List<Map<String, String>>!String do
  let rows = Pg.query(conn, sql <> " WHERE project_id = $1::bigint LIMIT 1025", [project])?
  if List.length(rows) > 1024 do
    return Err("#{source} exceeds 1024 rows")
  end
  Ok(rows)
end

## Read the generation and membership predicates under the caller's scoped
## snapshot. Only rollup consumers also need the dirty-bucket inventory.
pub fn read_scoped_event_visibility(conn :: borrow PgConn,
  project_id :: Int, include_dirty :: Bool) -> EventVisibilitySnapshot!String do
  let project = "#{project_id}"
  let scope = Pg.query(conn,
    "SELECT 1 WHERE public.event_visibility_project() = $1::bigint",
    [project])?
  if List.length(scope) != 1 do
    return Err("event visibility requires matching project and organization scopes")
  end
  let pending_rows = snapshot_rows(conn,
    "SELECT generation FROM public.event_pending_generations", project, "pending event generations")?
  let member_rows = snapshot_rows(conn,
    "SELECT template_id::text, parser_version, generation, rec_seq::text, old_generation, old_parser_version "
      <> "FROM public.event_published_members", project, "published event membership")?
  let dirty_rows = if include_dirty do
    snapshot_rows(conn,
      "SELECT event_id::text, left(env, 1025) AS env, extract(epoch FROM minute)::bigint * 1000 AS minute_ms, revision "
        <> "FROM public.rollup_dirty", project, "dirty event buckets")?
  else
    []
  end
  let pending = for fields in pending_rows do
    let row = PendingRow.from_row(fields)?
    row.generation
  end
  let published = for fields in member_rows do
    decode_member(fields)?
  end
  let dirty = for fields in dirty_rows do
    decode_dirty(fields)?
  end
  Ok(EventVisibilitySnapshot { project_id: project_id, pending: pending, published: published, dirty: dirty })
end

## Use the organization and project from the caller's authorization decision.
pub fn read_event_visibility(pool :: PoolHandle, org_id :: String, project_id :: Int) -> EventVisibilitySnapshot!String do
  if !valid_project(project_id) do
    return Err("authenticated project must be a positive UInt32")
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
    let _ = Pg.query(conn,
      "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org_id, "#{project_id}"])?
    read_scoped_event_visibility(conn, project_id, true)
  end)
end

fn identity_sql(identity :: EventIdentity) -> String!String do
  if identity.parser_version < 1 || !uint32(identity.parser_version) || !uint32(identity.generation) do
    return Err("event identity is outside UInt32")
  end
  Ok("(#{U64.to_string(identity.template_id)},#{identity.parser_version},#{identity.generation},#{U64.to_string(identity.rec_seq)})")
end

fn membership_sql(key :: String, entries :: List<String>, invert :: Bool) -> String do
  if List.length(entries) == 0 do
    return if invert do "1" else "0" end
  end
  let operator = if invert do "NOT IN" else "IN" end
  "#{key} #{operator} (#{String.join(entries, ",")})"
end

## Use a fresh journal decision for the same authorized project. Resolve person
## and field deletions to stable record identities across parser versions.
## Apply the returned predicate to bind.events before aggregating any rows.
pub fn compile_event_predicate(snapshot :: EventVisibilitySnapshot, journal :: EventDeletionJournal) -> EventReadPredicate!String do
  if !valid_project(snapshot.project_id) || snapshot.project_id != journal.project_id do
    return Err("event deletion journal must match the authorized project")
  end
  if List.length(snapshot.pending) > 1024 || List.length(snapshot.published) > 1024 do
    return Err("event visibility exceeds the predicate budget")
  end
  let tenant = "project_id = #{snapshot.project_id}"
  let journal_sql = case journal.deletions do
    EventDeletions.ProjectDeleted -> "0"
    EventDeletions.ExcludeRecords(records) ->
      if List.length(records) > 1024 do
        return Err("event deletion journal exceeds 1024 record identities")
      end
      membership_sql("rec_seq", List.map(records, U64.to_string), true)
  end
  let pending = for generation in snapshot.pending do
    if generation < 1 || !uint32(generation) do
      return Err("pending event generation must be a positive UInt32")
    end
    "#{generation}"
  end
  let published = for member in snapshot.published do
    if member.current.generation == 0 do
      return Err("published event generation must be positive")
    end
    identity_sql(member.current)?
  end
  let prior = List.flat_map(snapshot.published, fn member ->
    case member.prior do
      None -> []
      Some(identity) -> [identity]
    end
  end)
  let superseded = for identity in prior do
    identity_sql(identity)?
  end
  let key = "(template_id, parser_version, gen, rec_seq)"
  let visible = [
    tenant,
    journal_sql,
    membership_sql("gen", pending, true),
    "(gen = 0 OR (edge = 0 AND #{membership_sql(key, published, false)}))",
    "(edge != 0 OR #{membership_sql(key, superseded, true)})"
  ]
  Ok(EventReadPredicate { project_id: snapshot.project_id, sql: "(#{String.join(visible, " AND ")})" })
end
