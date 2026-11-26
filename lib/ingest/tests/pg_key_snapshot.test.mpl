from PgKeySnapshot import lookup_snapshot_at_for_test
from Ingest import KeyGrant

test("an uninitialized snapshot rejects authentication as unavailable") do
  assert_eq(lookup_snapshot_at_for_test(None, "fixture", 1_000),
    Err("ingest key snapshot has not loaded"))
end

test("snapshot is usable before the cutoff and expires at fifteen minutes") do
  let cutoff = 10_000 + 900_000_000_000
  case lookup_snapshot_at_for_test(Some(10_000), "fixture", cutoff - 1) do
    Ok(Some(key)) -> assert_eq(key.project_id, 17)
    _ -> assert(false)
  end
  assert_eq(lookup_snapshot_at_for_test(Some(10_000), "unknown", cutoff - 1), Ok(None))
  assert_eq(lookup_snapshot_at_for_test(Some(10_000), "fixture", cutoff),
    Err("ingest key snapshot expired"))
  assert_eq(lookup_snapshot_at_for_test(Some(10_000), "unknown", cutoff),
    Err("ingest key snapshot expired"))
end
