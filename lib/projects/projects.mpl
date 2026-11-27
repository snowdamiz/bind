from IngestKeyMaterial import mint_ingest_key
from Session import AuthenticatedSession

pub struct AuditActor do
  user_id :: String
  address :: String
  user_agent :: String
end

pub struct KeySpec do
  key_type :: String
  env :: String
  service_name :: String
  daily_byte_cap :: String
end

pub struct ResourceSummary do
  id :: String
  slug :: String
  name :: String
end deriving(Json)

pub struct SessionOrganization do
  id :: String
  slug :: String
  name :: String
  role :: String
  projects :: List<ResourceSummary>
end deriving(Json)

pub struct EnvironmentSummary do
  name :: String
end deriving(Json)

fn set_org(conn :: borrow PgConn, org_id :: String) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true)", [org_id])?
  Ok(())
end

fn named_resource(row :: Map<String, String>) -> ResourceSummary do
  ResourceSummary { id: Map.get(row, "id"), slug: Map.get(row, "slug"), name: Map.get(row, "name") }
end

fn can_manage(role :: String) -> Bool do
  role == "owner" || role == "admin"
end

fn listed_org(conn :: borrow PgConn,
  user_id :: String,
  org_id :: String) -> Option<SessionOrganization>!String do
  set_org(conn, org_id)?
  let rows = Pg.query(conn,
    """
    SELECT o.id AS org_id, o.slug AS org_slug, o.name AS org_name, m.role, p.id, p.slug, p.name
    FROM public.organizations o JOIN public.memberships m ON m.org_id = o.id
    LEFT JOIN public.projects p ON p.org_id = o.id AND (p.access = 'org' OR m.role IN ('owner', 'admin'))
    WHERE o.id = $1::uuid AND m.user_id = $2::uuid
    ORDER BY p.slug
    """,
    [org_id, user_id])?
  case rows do
    [] -> Ok(None)
    row :: _ ->
      let projects = List.filter(rows, fn project -> Map.get(project, "id") != "" end)
      Ok(Some(SessionOrganization {
        id: Map.get(row, "org_id"),
        slug: Map.get(row, "org_slug"),
        name: Map.get(row, "org_name"),
        role: Map.get(row, "role"),
        projects: List.map(projects, named_resource)
      }))
  end
end

# Call inside the transaction that authenticated this session. This function
# leaves both tenant settings empty when it finishes successfully.
pub fn list_session_orgs(conn :: borrow PgConn,
  session :: AuthenticatedSession) -> List<SessionOrganization>!String do
  set_org(conn, "")?
  let _ = Pg.query(conn, "SELECT set_config('bind.user_id', $1, true)", [session.user_id])?
  let memberships = Pg.query(conn,
    """
    SELECT org_id FROM public.memberships WHERE user_id = $1::uuid ORDER BY org_id
    """,
    [session.user_id])?
  let orgs = collect_orgs(conn, session.user_id, memberships, [])?
  let _ = Pg.query(conn, "SELECT set_config('bind.user_id', '', true)", [])?
  set_org(conn, "")?
  Ok(orgs)
end

fn collect_orgs(conn :: borrow PgConn,
  user_id :: String,
  pending :: List<Map<String, String>>,
  orgs :: List<SessionOrganization>) -> List<SessionOrganization>!String do
  case pending do
    [] -> Ok(List.reverse(orgs))
    row :: rest ->
      let org = listed_org(conn, user_id, Map.get(row, "org_id"))?
      case org do
        Some(value) -> collect_orgs(conn, user_id, rest, [value] ++ orgs)
        None -> collect_orgs(conn, user_id, rest, orgs)
      end
  end
end

pub fn authorize_org(conn :: borrow PgConn, org_id :: String, user_id :: String) -> Unit!String do
  set_org(conn, org_id)?
  # Keep the authorized membership stable until the mutation commits.
  let rows = Pg.query(conn,
    """
    SELECT role FROM public.memberships WHERE org_id = $1::uuid AND user_id = $2::uuid FOR SHARE
    """,
    [org_id, user_id])?
  case rows do
    [] -> Err("resource_not_found")
    row :: _ ->
      if can_manage(Map.get(row, "role")) do
        Ok(())
      else
        Err("project_access_denied")
      end
  end
end

pub fn manage_project(conn :: borrow PgConn,
  org_id :: String,
  project_id :: String) -> Unit!String do
  let rows = Pg.query(conn,
    """
    SELECT id FROM public.projects WHERE org_id = $1::uuid AND id = $2::bigint
    """,
    [org_id, project_id])?
  if List.length(rows) == 0 do
    return Err("resource_not_found")
  end
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project_id])?
  # All environment and key writes in a project share this transaction lock.
  let _ = Pg.query(conn,
    "SELECT pg_advisory_xact_lock(4708386200000000 + $1::bigint)",
    [project_id])?
  Ok(())
end

pub fn request_project_deletion(conn :: borrow PgConn,
  principal :: AuditActor,
  project_id :: String,
  authenticated_at :: Int,
  body :: String) -> Json!String do
  let rows = Pg.query(conn,
    """
    SELECT outcome, request_id::text, deletion_epoch::text FROM public.deletion_submit_project(
        $1::bigint, $2::uuid, $3::bigint, $4, nullif($5, '')::inet, nullif($6, ''))
    """,
    [
      project_id,
      principal.user_id,
      "#{authenticated_at}",
      body,
      principal.address,
      principal.user_agent
    ])?
  case rows do
    [row] ->
      case Map.get(row, "outcome") do
        "accepted" -> Ok(json {
          request_id: Map.get(row, "request_id"),
          deletion_epoch: Map.get(row, "deletion_epoch"),
          status: "accepted"
        })
        outcome -> Err(outcome)
      end
    _ -> Err("deletion_request_unavailable")
  end
end

fn audit(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  project_id :: String,
  action :: String,
  target_type :: String,
  target_id :: String,
  metadata :: Json) -> Unit!String do
  let _ = Pg.execute(conn,
    """
    INSERT INTO public.audit_log
      (org_id, project_id, actor_type, actor_id, action, target_type, target_id, client_address, user_agent, metadata)
    VALUES ($1::uuid, nullif($2, '')::bigint, 'user', $3, $4, $5, $6,
      nullif($7, '')::inet, nullif($8, ''), $9::jsonb)
    """,
    [
      org_id,
      project_id,
      principal.user_id,
      action,
      target_type,
      target_id,
      principal.address,
      principal.user_agent,
      Json.encode(metadata)
    ])?
  Ok(())
end

pub fn create_org(conn :: borrow PgConn,
  principal :: AuditActor,
  slug :: String,
  name :: String) -> (String, ResourceSummary)!String do
  let ids = Pg.query(conn, "SELECT gen_random_uuid() AS id", [])?
  let id = Map.get(List.head(ids), "id")
  set_org(conn, id)?
  let rows = Pg.query(conn,
    """
    INSERT INTO public.organizations (id, slug, name) VALUES ($1::uuid, $2, $3)
    ON CONFLICT (slug) DO NOTHING RETURNING id, slug, name
    """,
    [id, slug, name])?
  case rows do
    [] -> Err("slug_taken")
    row :: _ ->
      let _ = Pg.execute(conn,
        """
        INSERT INTO public.memberships (org_id, user_id, role) VALUES ($1::uuid, $2::uuid, 'owner')
        """,
        [id, principal.user_id])?
      audit(conn,
        principal,
        id,
        "",
        "organization.create",
        "organization",
        id,
        json { slug: slug })?
      Ok((id, named_resource(row)))
  end
end

pub fn create_project(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  slug :: String,
  name :: String) -> (String, ResourceSummary)!String do
  let rows = Pg.query(conn,
    """
    INSERT INTO public.projects (org_id, slug, name) VALUES ($1::uuid, $2, $3)
    ON CONFLICT (org_id, slug) DO NOTHING RETURNING id, slug, name
    """,
    [org_id, slug, name])?
  case rows do
    [] -> Err("slug_taken")
    row :: _ ->
      let id = Map.get(row, "id")
      audit(conn, principal, org_id, id, "project.create", "project", id, json { slug: slug })?
      Ok((id, named_resource(row)))
  end
end

pub fn create_env(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  project_id :: String,
  name :: String) -> Unit!String do
  let added = Pg.execute(conn,
    """
    INSERT INTO public.environments (project_id, name) VALUES ($1::bigint, $2)
    ON CONFLICT DO NOTHING
    """,
    [project_id, name])?
  if added == 0 do
    return Err("environment_exists")
  end
  audit(conn, principal, org_id, project_id, "environment.create", "environment", name, json { })
end

pub fn list_envs(conn :: borrow PgConn, project_id :: String) -> List<EnvironmentSummary>!String do
  let rows = Pg.query(conn,
    """
    SELECT name FROM public.environments WHERE project_id = $1::bigint ORDER BY name
    """,
    [project_id])?
  Ok(List.map(rows, fn row -> EnvironmentSummary { name: Map.get(row, "name") } end))
end

pub fn delete_env(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  project_id :: String,
  name :: String) -> Unit!String do
  let bound = Pg.query(conn,
    """
    SELECT 1 FROM public.ingest_keys WHERE project_id = $1::bigint AND env = $2 LIMIT 1
    """,
    [project_id, name])?
  if List.length(bound) > 0 do
    return Err("environment_has_keys")
  end
  let deleted = Pg.execute(conn,
    """
    DELETE FROM public.environments WHERE project_id = $1::bigint AND name = $2
    """,
    [project_id, name])?
  if deleted == 0 do
    return Err("resource_not_found")
  end
  audit(conn, principal, org_id, project_id, "environment.delete", "environment", name, json { })
end

fn check_env(conn :: borrow PgConn, project_id :: String, env :: String) -> Unit!String do
  if env == "" do
    return Ok(())
  end
  let rows = Pg.query(conn,
    """
    SELECT 1 FROM public.environments WHERE project_id = $1::bigint AND name = $2
    """,
    [project_id, env])?
  if List.length(rows) == 0 do
    Err("environment_unknown")
  else
    Ok(())
  end
end

fn request_id_hash(request_id :: String) -> String do
  if request_id == "" do
    ""
  else
    Crypto.sha256_hex(Bytes.from_utf8(request_id))
  end
end

fn key_metadata(spec :: KeySpec, request_id :: String, replaces :: String) -> Json do
  json {
    key_type: spec.key_type,
    request_id_hash: request_id_hash(request_id),
    replaces_key_id: replaces
  }
end

fn insert_key(conn :: borrow PgConn,
  project_id :: String,
  spec :: KeySpec,
  slot :: String,
  tries :: Int) -> (String, Json)!String do
  if tries == 0 do
    return Err("key_id_generation_failed")
  end
  let key = mint_ingest_key(spec.key_type)?
  let inserted = Pg.execute(conn,
    """
    INSERT INTO public.ingest_keys
      (key_id, key_hash, project_id, key_type, slot, env, service, daily_byte_cap)
    VALUES ($1, decode($2, 'hex'), $3::bigint, $4, $5::smallint,
      nullif($6, ''), nullif($7, ''), nullif($8, '')::bigint)
    ON CONFLICT (key_id) DO NOTHING
    """,
    [
      key.id,
      key.digest,
      project_id,
      spec.key_type,
      slot,
      spec.env,
      spec.service_name,
      spec.daily_byte_cap
    ])?
  if inserted == 0 do
    return insert_key(conn, project_id, spec, slot, tries - 1)
  end
  Ok((key.id, json { id: key.id, key: key.plaintext }))
end

fn check_key_request(conn :: borrow PgConn,
  project_id :: String,
  request_id :: String,
  previous_key_id :: String) -> Unit!String do
  # Audit rows remember completed requests after the replacement has been revoked.
  let rows = Pg.query(conn,
    """
    SELECT 1 FROM public.audit_log WHERE project_id = $1::bigint
      AND action IN ('ingest_key.issue', 'ingest_key.rotate')
      AND (($2 <> '' AND metadata->>'request_id_hash' = $2)
        OR ($3 <> '' AND metadata->>'replaces_key_id' = $3))
    LIMIT 1
    """,
    [project_id, request_id_hash(request_id), previous_key_id])?
  if List.length(rows) > 0 do
    Err("key_request_already_applied")
  else
    Ok(())
  end
end

pub fn issue_key(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  project_id :: String,
  spec :: KeySpec,
  request_id :: String) -> Json!String do
  check_key_request(conn, project_id, request_id, "")?
  let active = Pg.query(conn,
    """
    SELECT 1 FROM public.ingest_keys WHERE project_id = $1::bigint AND key_type = $2 AND revoked_at IS NULL
    """,
    [project_id, spec.key_type])?
  if List.length(active) > 0 do
    return Err("key_already_active")
  end
  check_env(conn, project_id, spec.env)?
  let (id, body) = insert_key(conn, project_id, spec, "1", 4)?
  audit(conn,
    principal,
    org_id,
    project_id,
    "ingest_key.issue",
    "ingest_key",
    id,
    key_metadata(spec, request_id, ""))?
  Ok(body)
end

pub fn rotate_key(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  project_id :: String,
  key_id :: String,
  request_id :: String,
  authenticated_at :: Int) -> Json!String do
  let step_up = Pg.query(conn,
    """
    SELECT 1 WHERE to_timestamp($1::double precision) > statement_timestamp() - interval '10 minutes'
      AND to_timestamp($1::double precision) <= statement_timestamp()
    """,
    ["#{authenticated_at}"])?
  if List.length(step_up) == 0 do
    return Err("step_up_required")
  end
  check_key_request(conn, project_id, request_id, key_id)?
  let keys = Pg.query(conn,
    """
    SELECT key_type, slot, env, service, daily_byte_cap FROM public.ingest_keys
    WHERE project_id = $1::bigint AND key_id = $2 AND revoked_at IS NULL
    """,
    [project_id, key_id])?
  case keys do
    [] -> Err("resource_not_found")
    previous :: _ ->
      let key_type = Map.get(previous, "key_type")
      let overlap = Pg.query(conn,
        """
        SELECT 1 FROM public.ingest_keys
        WHERE project_id = $1::bigint AND key_type = $2 AND revoked_at IS NULL AND key_id <> $3
        """,
        [project_id, key_type, key_id])?
      if List.length(overlap) > 0 do
        return Err("key_slots_full")
      end
      let slot = if Map.get(previous, "slot") == "1" do
        "2"
      else
        "1"
      end
      let spec = KeySpec {
        key_type: key_type,
        env: Map.get(previous, "env"),
        service_name: Map.get(previous, "service"),
        daily_byte_cap: Map.get(previous, "daily_byte_cap")
      }
      let (id, body) = insert_key(conn, project_id, spec, slot, 4)?
      audit(conn,
        principal,
        org_id,
        project_id,
        "ingest_key.rotate",
        "ingest_key",
        id,
        key_metadata(spec, request_id, key_id))?
      Ok(body)
  end
end

pub fn revoke_key(conn :: borrow PgConn,
  principal :: AuditActor,
  org_id :: String,
  project_id :: String,
  key_id :: String) -> Unit!String do
  let revoked = Pg.execute(conn,
    """
    UPDATE public.ingest_keys SET revoked_at = greatest(clock_timestamp(), created_at)
    WHERE project_id = $1::bigint AND key_id = $2 AND revoked_at IS NULL
    """,
    [project_id, key_id])?
  if revoked == 0 do
    let rows = Pg.query(conn,
      """
      SELECT 1 FROM public.ingest_keys WHERE project_id = $1::bigint AND key_id = $2
      """,
      [project_id, key_id])?
    if List.length(rows) == 0 do
      return Err("resource_not_found")
    end
    return Ok(())
  end
  audit(conn, principal, org_id, project_id, "ingest_key.revoke", "ingest_key", key_id, json { })
end

pub fn list_keys(conn :: borrow PgConn, project_id :: String) -> Json!String do
  let rows = Pg.query(conn,
    """
    SELECT coalesce(jsonb_agg(jsonb_build_object('id', key_id, 'kind', key_type,
      'env', env, 'service', service, 'daily_byte_cap', daily_byte_cap,
      'created_at', created_at, 'last_used_at', last_used_at, 'revoked_at', revoked_at)
      ORDER BY created_at, key_id), '[]'::jsonb) AS keys
    FROM public.ingest_keys WHERE project_id = $1::bigint
    """,
    [project_id])?
  Json.parse(Map.get(List.head(rows), "keys"))
end
