from LoadDeletion import lock_deletion_mask, record_excluded
from LoadPlan import (
  WriteTarget,
  LoadTable,
  ExpectedPart,
  PartObservation,
  reconcile_part,
  table_text
)
from LoadPlanStore import active_unit, unmarked_parts, chunk_spans
from RecordJson import JsonValue, encode_json_value
from WriteReplica import (
  DirectReplica,
  ReplicaCredentials,
  require_direct_transport,
  check_replica,
  check_writer,
  observe_chunk,
  terminal_event,
  insert_body,
  send_insert
)

pub struct DispatchConfig do
  incarnation :: String
  ingress_generation :: Int
  credentials :: ReplicaCredentials
end

struct WriteRequest do
  shard_id :: Int
  epoch :: Int
  holder :: String
  first_ordinal :: Int
end deriving(Row)

struct Outstanding do
  query_id :: String
  incarnation :: String
  ingress_generation :: Int
  writer_user :: String
  first_ordinal :: Int
  table_name :: String
  state :: String
end deriving(Row)

struct SendPermit do
  query_id :: String
  table_name :: LoadTable
  token :: String
  body :: String
end

fn authority_args() -> String do
  "$1::uuid, $2::integer, $3::integer, $4::bigint, $5::text, $6::bigint"
end

fn parameters(replica :: DirectReplica, request :: WriteRequest) -> List<String> do
  [
    replica.incarnation,
    "#{replica.ingress_generation}",
    "#{request.shard_id}",
    "#{request.epoch}",
    request.holder,
    "#{request.first_ordinal}"
  ]
end

fn read_replica(conn :: borrow PgConn, config :: DispatchConfig) -> DirectReplica!String do
  let rows = Pg.query(conn,
    "SELECT incarnation::text, endpoint, server_uuid::text, database_name, replica_name, "
      <> "logs_path, events_path, reader_user, writer_user, ingress_generation "
      <> "FROM public.loader_write_targets WHERE incarnation = $1::uuid AND ingress_generation = $2::integer "
      <> "AND NOT frozen",
    [config.incarnation, "#{config.ingress_generation}"])?
  case rows do
    [row] -> DirectReplica.from_row(row)
    _ -> Err("loader dispatcher has no qualified target for its ingress generation")
  end
end

fn next_request(conn :: borrow PgConn,
  replica :: DirectReplica,
  after_shard :: Int) -> Option<WriteRequest>!String do
  let rows = Pg.query(conn,
    "SELECT request.shard_id, request.epoch, request.holder, request.first_ordinal "
      <> "FROM public.loader_write_requests AS request JOIN public.loader_write_shards AS mapping USING (shard_id) "
      <> "JOIN public.loader_shards AS shard USING (shard_id) "
      <> "JOIN public.loader_units AS unit ON (unit.shard_id, unit.first_ordinal) = (request.shard_id, request.first_ordinal) "
      <> "WHERE mapping.incarnation = $1::uuid AND unit.target_incarnation = $1::text "
      <> "AND unit.settled_at IS NULL AND shard.lease_until > clock_timestamp() "
      <> "AND (request.epoch, request.holder) = (shard.lease_epoch, shard.lease_holder) "
      <> "AND (EXISTS (SELECT FROM public.loader_write_next_group(request.shard_id, request.first_ordinal)) "
      <> "OR EXISTS (SELECT FROM public.loader_write_attempts AS attempt WHERE attempt.shard_id = request.shard_id "
      <> "AND attempt.state <> 'terminal')) "
      <> "ORDER BY request.shard_id <= $2::integer, request.shard_id LIMIT 1",
    [replica.incarnation, "#{after_shard}"])?
  case rows do
    [] -> Ok(None)
    [row] -> Ok(Some(WriteRequest.from_row(row)?))
    _ -> Err("loader dispatcher returned multiple write requests")
  end
end

fn outstanding(conn :: borrow PgConn, shard_id :: Int) -> Option<Outstanding>!String do
  let rows = Pg.query(conn,
    "SELECT query_id::text, incarnation::text, ingress_generation, writer_user, first_ordinal, table_name, state "
      <> "FROM public.loader_write_attempts WHERE shard_id = $1::integer AND state <> 'terminal'",
    ["#{shard_id}"])?
  case rows do
    [] -> Ok(None)
    [row] -> Ok(Some(Outstanding.from_row(row)?))
    _ -> Err("loader dispatcher found multiple outstanding attempts")
  end
end

fn drain(conn :: borrow PgConn,
  replica :: DirectReplica,
  creds :: ReplicaCredentials,
  request :: WriteRequest,
  attempt :: Outstanding) -> Unit!String do
  if (attempt.incarnation,
    attempt.ingress_generation,
    attempt.writer_user,
    attempt.first_ordinal) != (replica.incarnation,
      replica.ingress_generation,
      replica.writer_user,
      request.first_ordinal) do
    return Err("outstanding write attempt cannot prove continuity with its recorded target and unit")
  end
  let evidence = if attempt.state == "reserved" do
    # Locking and canceling even a same-epoch reservation is safe. A delayed
    # dispatcher must still win the reserved-to-dispatched transition.
    "unsent"
  else
    check_replica(replica, creds)?
    case terminal_event(replica, creds, attempt.query_id, attempt.table_name)? do
      Some(event) -> event
      None -> return Err("shard #{request.shard_id} is waiting for terminal evidence for query #{attempt.query_id}")
    end
  end
  let _ = Pg.query(conn,
    "SELECT public.loader_write_record_terminal(" <> authority_args() <> ", $7::uuid, $8, $9)",
    parameters(replica, request) ++ [attempt.query_id, attempt.state, evidence])?
  Ok(())
end

fn record_mark(conn :: borrow PgConn,
  replica :: DirectReplica,
  request :: WriteRequest,
  part :: ExpectedPart,
  observations :: List<PartObservation>) -> Unit!String do
  let evidence = for observation in observations do
    ("#{observation.partition_day}",
      JsonArray(List.map(observation.rec_seqs, fn id -> JsonString(id) end)))
  end
  let observed = encode_json_value(JsonObject(evidence))?
  let _ = Pg.query(conn,
    "SELECT public.loader_write_mark(" <> authority_args() <> ", $7::integer, $8, $9::jsonb)",
    parameters(replica, request)
      ++ ["#{part.key.chunk}", table_text(part.key.table_name), observed])?
  Ok(())
end

fn reconcile(conn :: borrow PgConn,
  replica :: DirectReplica,
  creds :: ReplicaCredentials,
  request :: WriteRequest,
  target :: WriteTarget,
  group :: List<ExpectedPart>,
  first :: ExpectedPart) -> Option<SendPermit>!String do
  check_replica(replica, creds)?
  let spans = chunk_spans(conn, request.shard_id, target, first.key.chunk)?
  let seen = observe_chunk(replica, creds, first.key.table_name, spans)?
  let deleted = lock_deletion_mask(conn, request.shard_id, request.epoch, request.first_ordinal)?
  let expected_days = Set.from_list(List.map(group, fn part -> part.key.partition_day end))
  if List.any(Map.keys(seen), fn day -> !Set.contains(expected_days, day) end) do
    return Err("ClickHouse chunk contains rec_seq identities in an unexpected partition")
  end
  let results = for part in group do
    let ids = if Map.has_key(seen, part.key.partition_day) do
      Map.get(seen, part.key.partition_day)
    else
      []
    end
    # A journal exclusion satisfies this original position even when cleanup
    # has removed it. Keep observed IDs so unexpected rows and duplicates fail.
    let present = Set.from_list(ids)
    let excluded = List.filter(part.rows,
      fn row -> !Set.contains(present, row.rec_seq)
        && record_excluded(deleted, row.project_id, row.rec_seq) end)
    let covered = ids ++ List.map(excluded, fn row -> row.rec_seq end)
    (part.key, reconcile_part(request.shard_id, target, part, covered)?)
  end
  # Check every partition for duplicates and misplaced identities before
  # reserving a write, even when the first partition has a hole.
  let repairs = List.flat_map(results,
    fn entry -> case entry do
      (key, Repair(token, missing)) -> [(key, token, missing)]
      _ -> []
    end end)
  case repairs do
    [] ->
      let complete = List.flat_map(results,
        fn entry -> case entry do
          (_, AlreadyPresent(observation)) -> [observation]
          _ -> []
        end end)
      record_mark(conn, replica, request, first, complete)?
      Ok(None)
    (key, token, missing) :: _ ->
      let pin = case active_unit(conn, request.shard_id)? do
        Some(active) -> active
        None -> return Err("loader write lost its prepared unit")
      end
      let body = insert_body(key.table_name, pin.retention_days, missing)?
      let ids = encode_json_value(JsonArray(List.map(missing,
        fn row -> JsonString(row.rec_seq) end)))?
      let rows = Pg.query(conn,
        "SELECT public.loader_write_reserve("
          <> authority_args()
          <> ", $7::integer, $8, $9::integer, $10::jsonb, $11)::text AS query_id",
        parameters(replica, request)
          ++ ["#{key.chunk}", table_text(key.table_name), "#{key.partition_day}", ids, token])?
      case rows do
        [row] -> Ok(Some(SendPermit {
          query_id: Map.get(row, "query_id"),
          table_name: key.table_name,
          token: token,
          body: body
        }))
        _ -> Err("loader write reservation returned no query ID")
      end
  end
end

fn locked_step(conn :: borrow PgConn,
  replica :: DirectReplica,
  creds :: ReplicaCredentials,
  request :: WriteRequest) -> Option<SendPermit>!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_write_lock(" <> authority_args() <> ")",
    parameters(replica, request))?
  case outstanding(conn, request.shard_id)? do
    Some(attempt) ->
      drain(conn, replica, creds, request, attempt)?
      Ok(None)
    None ->
      let target = WriteTarget {
        first_ordinal: request.first_ordinal,
        incarnation: replica.incarnation
      }
      let parts = unmarked_parts(conn, request.shard_id, target)?
      case parts do
        [] -> Ok(None)
        first :: _ ->
          let group = List.filter(parts,
            fn part -> part.key.chunk == first.key.chunk
              && table_text(part.key.table_name) == table_text(first.key.table_name) end)
          reconcile(conn, replica, creds, request, target, group, first)
      end
  end
end

fn dispatch_request(conn :: borrow PgConn,
  replica :: DirectReplica,
  creds :: ReplicaCredentials,
  request :: WriteRequest) -> Unit!String do
  Pg.begin(conn)?
  let permit = case locked_step(conn, replica, creds, request) do
    Ok(decision) ->
      Pg.commit(conn)?
      decision
    Err(reason) ->
      let _ = Pg.rollback(conn)
      return Err(reason)
  end
  case permit do
    None -> Ok(())
    Some(permit) ->
      check_writer(replica, creds, permit.table_name)?
      Pg.transaction(conn,
        fn(tx :: borrow PgConn) do
          let rows = Pg.query(tx,
            "SELECT public.loader_write_dispatch(" <> authority_args() <> ", $7::uuid) AS admitted",
            parameters(replica, request) ++ [permit.query_id])?
          case rows do
            [row] ->
              if Map.get(row, "admitted") == "t" do
                Ok(())
              else
                Err("loader write reservation lost its send permit")
              end
            _ -> Err("loader write admission returned no status")
          end
        end)?
      case send_insert(replica,
        creds,
        permit.query_id,
        permit.table_name,
        permit.token,
        permit.body) do
        Ok(_) -> Ok(())
        Err(reason) -> Err("loader query #{permit.query_id} awaits terminal evidence after #{reason}")
      end
  end
end

fn dispatch_once(conn :: borrow PgConn,
  config :: DispatchConfig,
  after_shard :: Int) -> Int!String do
  let _ = Pg.execute(conn, "SET statement_timeout = '25000ms'", [])?
  let _ = Pg.execute(conn, "SET idle_in_transaction_session_timeout = '25000ms'", [])?
  let rows = Pg.query(conn, "SELECT current_user AS role", [])?
  if List.length(rows) != 1 || Map.get(List.head(rows), "role") != "bind_load_dispatcher" do
    return Err("loader dispatcher requires the bind_load_dispatcher PostgreSQL role")
  end
  let replica = read_replica(conn, config)?
  case next_request(conn, replica, after_shard)? do
    None -> Ok(-1)
    Some(request) ->
      case dispatch_request(conn, replica, config.credentials, request) do
        Ok(_) -> ()
        Err(reason) -> io_eprintln("loader dispatcher: shard #{request.shard_id}: #{reason}")
      end
      Ok(request.shard_id)
  end
end

## Run one turn with a fresh connection so an uncertain COMMIT can never
## leave a reusable session. Only this process receives the write credential.
pub fn dispatch_next(database_url :: String,
  config :: DispatchConfig,
  after_shard :: Int) -> Int!String do
  require_direct_transport()?
  let conn = case Pg.connect(database_url) do
    Ok(connection) -> connection
    Err(_) -> return Err("loader dispatcher PostgreSQL connection failed")
  end
  let result = dispatch_once(conn, config, after_shard)
  Pg.close(conn)
  result
end
