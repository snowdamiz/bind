from Ingest import (
  DurableReceipt,
  DurableSink,
  IngestBatch,
  register_batch_route
)
from PgKeySnapshot import start_pg_key_snapshot
from Record import encode_record

struct FixtureSink do
  directory :: String
end

impl DurableSink for FixtureSink do
  fn persist_batch(self, batch :: IngestBatch) -> DurableReceipt!String do
    let path = self.directory <> "/" <> batch.batch_id
    if File.exists(path <> ".fail") do
      return Err("fixture sink failed")
    end
    if File.exists(path <> ".hold") do
      File.write(path <> ".entered", "")?
      let deadline = Monotonic.now_nanos() + 5_000_000_000
      while File.exists(path <> ".hold") do
        if Monotonic.now_nanos() >= deadline do
          return Err("fixture sink timed out")
        end
        Timer.sleep(10)
      end
    end
    let records = for record in batch.records do
      encode_record(record)?
    end
    let receipt = json {
      batch_id: batch.batch_id,
      key_id: batch.key.key_id,
      project_id: batch.key.project_id,
      dropped: batch.dropped,
      wire_bytes: batch.wire_bytes
    }
    File.write(path, String.join([Json.encode(receipt)] ++ records, "\n") <> "\n")?
    Ok(Committed)
  end
end

pub fn serve_fixture(decode_gzip :: Fun(Bytes, Int) -> Bytes!String) do
  Process.install_shutdown_signals()
  let keys = start_pg_key_snapshot(Env.get("BIND_INGEST_FIXTURE_PG_URL", ""))
  let sink = FixtureSink { directory: Env.get("BIND_INGEST_FIXTURE_SINK", "") }
  HTTP.serve(register_batch_route(HTTP.router(), keys, sink, decode_gzip),
    Env.get_int("HTTP_PORT", 18081))
end
