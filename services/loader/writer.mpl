from LoadMeta import LoaderLease
from ShardLoader import LoadProcessor

fn request_unit(conn :: borrow PgConn, lease :: LoaderLease) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_request_write($1::integer, $2::bigint, $3::text)",
    ["#{lease.shard_id}", "#{lease.epoch}", lease.holder])?
  Ok(())
end

## The dispatcher reads only prepared units. The finish transaction owns ledger,
## segment and watermark updates and calls the planner's settle_unit.
pub fn prepared_write_processor(database_url :: String) -> LoadProcessor do
  fn(lease :: LoaderLease) do
    let conn = Pg.connect(database_url)?
    let outcome = request_unit(conn, lease)
    Pg.close(conn)
    outcome
  end
end
