from Ingest import (
  KeyGrant,
  KeySnapshot
)

struct Snapshot do
  keys :: Map<String, KeyGrant>
  loaded_at_ns :: Int
end

service SnapshotCache do
  fn init() -> Option<Snapshot> do
    None
  end

  cast Replace(snapshot :: Snapshot) do |_state|
    Some(snapshot)
  end

  call Lookup(digest :: String) :: Option<KeyGrant>!String do |state|
    (state, lookup(state, digest, Monotonic.now_nanos()))
  end
end

pub struct PgKeySnapshot do
  cache :: Pid
end

impl KeySnapshot for PgKeySnapshot do
  fn lookup_key(self, digest :: String) -> Option<KeyGrant>!String do
    SnapshotCache.lookup(self.cache, digest)
  end
end

pub fn start_pg_key_snapshot(url :: String) -> PgKeySnapshot do
  let cache = SnapshotCache.start()
  let _ = spawn(refresh, url, cache)
  PgKeySnapshot { cache: cache }
end

fn lookup(snapshot :: Option<Snapshot>,
  digest :: String,
  now_ns :: Int) -> Option<KeyGrant>!String do
  case snapshot do
    None -> Err("ingest key snapshot has not loaded")
    Some(current) ->
      if now_ns - current.loaded_at_ns >= 900_000_000_000 do
        Err("ingest key snapshot expired")
      else if Map.has_key(current.keys, digest) do
        Ok(Some(Map.get(current.keys, digest)))
      else
        Ok(None)
      end
  end
end

actor refresh(url :: String, cache :: Pid) do
  while !Process.shutdown_requested() do
    let started_ns = Monotonic.now_nanos()
    case read_snapshot(url, started_ns) do
      Ok(snapshot) -> SnapshotCache.replace(cache, snapshot)
      Err(_) -> ()
    end
    let elapsed_ms = (Monotonic.now_nanos() - started_ns) / 1_000_000
    Timer.sleep(if elapsed_ms < 5_000 do
      5_000 - elapsed_ms
    else
      1
    end)
  end
end

fn read_snapshot(url :: String, started_ns :: Int) -> Snapshot!String do
  let conn = Pg.connect(url)?
  let rows = read_active_keys(conn)
  Pg.close(conn)
  let rows = rows?
  let keys = collect_keys(rows, Map.new())?
  Ok(Snapshot { keys: keys, loaded_at_ns: started_ns })
end

fn read_active_keys(conn :: borrow PgConn) -> List<Map<String, String>>!String do
  let role = Pg.query(conn,
    "SELECT (current_user = 'bind_gateway' AND row_security_active('public.ingest_keys')) AS allowed",
    [])?
  if Map.get(List.head(role), "allowed") != "t" do
    return Err("active ingest key reads require the bind_gateway RLS policy")
  end
  # The gateway RLS policy hides revoked rows. Select only the columns granted to the gateway.
  Pg.query(conn,
    "SELECT key_id, encode(key_hash, 'hex') AS digest, project_id, env, service FROM public.ingest_keys",
    [])
end

fn optional_scope(value :: String) -> Option<String> do
  # Pg.query represents SQL NULL as an empty string. The schema requires nonempty scope names.
  if value == "" do
    None
  else
    Some(value)
  end
end

fn collect_keys(rows :: List<Map<String, String>>,
  keys :: Map<String, KeyGrant>) -> Map<String, KeyGrant>!String do
  if List.length(rows) == 0 do
    return Ok(keys)
  end
  let row = List.head(rows)
  let digest = Map.get(row, "digest")
  let project_id = case String.to_int(Map.get(row, "project_id")) do
    Some(id) -> id
    None -> return Err("invalid ingest key project ID")
  end
  let grant = KeyGrant {
    key_id: Map.get(row, "key_id"),
    project_id: project_id,
    env: optional_scope(Map.get(row, "env")),
    service_name: optional_scope(Map.get(row, "service"))
  }
  collect_keys(List.tail(rows), Map.put(keys, digest, grant))
end
