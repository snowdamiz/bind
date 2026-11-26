pub fn lookup_snapshot_at_for_test(loaded_at_ns :: Option<Int>,
  digest :: String,
  now_ns :: Int) -> Option<KeyGrant>!String do
  let grant = KeyGrant { key_id: "fixture1", project_id: 17, env: None, service_name: None }
  let snapshot = case loaded_at_ns do
    None
    Some(loaded_at) -> Some(Snapshot { keys: %{"fixture" => grant}, loaded_at_ns: loaded_at })
  end
  lookup(snapshot, digest, now_ns)
end
