from RegistrySnapshot import BundleKey, ProjectSnapshot, current_version, read_at

fn publish_row(conn :: borrow PgConn, project :: Int, content :: String) -> Int!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
  let rows = Pg.query(conn,
    "INSERT INTO public.registry_project_snapshots (project_id, bundle) VALUES ($1::bigint, $2::jsonb) "
      <> "RETURNING snapshot_version",
    ["#{project}", content])?
  case String.to_int(Map.get(List.head(rows), "snapshot_version")) do
    Some(version) -> Ok(version)
    None -> Err("fixture did not allocate a registry version")
  end
end

fn expect_published(snapshot :: ProjectSnapshot, version :: Int, content :: String) -> BundleKey do
  case snapshot.bundle do
    Published(key, body) ->
      assert_eq(key.project_id, snapshot.project_id)
      assert_eq(key.version, version)
      assert_eq(body, content)
      key
    _ -> panic("expected a fetched project bundle")
  end
end

fn expect_cached(snapshot :: ProjectSnapshot, as_of :: Int, key :: BundleKey) do
  assert_eq(snapshot.as_of_snapshot, as_of)
  case snapshot.bundle do
    Unchanged(found) ->
      assert_eq(found.project_id, key.project_id)
      assert_eq(found.version, key.version)
    _ -> panic("expected the cached project bundle")
  end
end

fn expect_empty(snapshot :: ProjectSnapshot) do
  case snapshot.bundle do
    Empty -> assert(true)
    _ -> panic("expected an empty project snapshot")
  end
end

fn assert_unscoped(loader :: PoolHandle) -> Unit!String do
  let rows = Pool.query(loader,
    "SELECT coalesce(current_setting('bind.project_id', true), '') AS project",
    [])?
  assert_eq(Map.get(List.head(rows), "project"), "")
  Ok(())
end

fn exercise(loader :: PoolHandle, writer :: PoolHandle) -> Unit!String do
  let initial = current_version(loader)?
  assert_eq(initial, 1)
  expect_empty(read_at(loader, 1, initial, None)?)
  expect_empty(read_at(loader, 2, initial, None)?)
  let active = """{"status": "active", "versions": [1, 2]}"""
  let first = Repo.transaction(writer,
    fn(conn :: borrow PgConn) do
      let version = publish_row(conn, 1, active)?
      let inserted = Pg.execute(conn,
        "INSERT INTO public.registry_live_versions (project_id, template_id, parser_version, published_snapshot_version) "
          <> "SELECT project_id, template_id, version, $1::bigint FROM public.registry_parser_specs",
        ["#{version}"])?
      assert_eq(inserted, 2)
      Ok(version)
    end)?
  assert_eq(first, 2)
  assert_eq(current_version(loader)?, first)
  let first_read = read_at(loader, 1, first, None)?
  assert_eq(first_read.as_of_snapshot, first)
  let key = expect_published(first_read, first, active)
  expect_cached(read_at(loader, 1, first, Some(key))?, first, key)
  expect_empty(read_at(loader, 2, first, Some(key))?)
  assert_unscoped(loader)?
  let pin = current_version(loader)?
  let _ = Pool.query(loader,
    """
    SELECT public.loader_pin_unit(1, 1, $1::bigint, '{"1":30,"2":30}'::jsonb,
        jsonb_build_array(jsonb_build_object('gateway_id', 'snapshot', 'boot_id', 'boot',
            'segment_no', 1, 'wire_sha256', repeat('a', 64), 'original_rows', 2,
            'flush_ns', $2::bigint, 'closed', false)))
    """,
    ["#{pin}", Env.get("BIND_TEST_FLUSH_NS", "")])?
  let other = """{"versions": [1]}"""
  let foreign = Repo.transaction(writer,
    fn(conn :: borrow PgConn) -> publish_row(conn, 2, other) end)?
  assert_eq(foreign, 3)
  assert_eq(current_version(loader)?, foreign)
  expect_cached(read_at(loader, 1, foreign, Some(key))?, foreign, key)
  let foreign_key = expect_published(read_at(loader, 2, foreign, Some(key))?, foreign, other)
  let _ = expect_published(read_at(loader, 1, foreign, Some(foreign_key))?, first, active)
  let aborted :: Result<Unit, String> = Repo.transaction(writer,
    fn(conn :: borrow PgConn) do
      let pending = publish_row(conn, 1, """{"uncommitted": true}""")?
      assert_eq(pending, 4)
      assert_eq(current_version(loader)?, foreign)
      assert(Result.is_err(read_at(loader, 1, pending, None)))
      expect_cached(read_at(loader, 1, foreign, Some(key))?, foreign, key)
      Err("fixture rollback")
    end)
  assert_eq(aborted, Err("fixture rollback"))
  assert_eq(current_version(loader)?, foreign)
  assert(Result.is_err(read_at(loader, 1, 4, None)))
  assert_unscoped(loader)?
  let retired = """{"status": "retired", "versions": []}"""
  let latest = Repo.transaction(writer,
    fn(conn :: borrow PgConn) do
      let version = publish_row(conn, 1, retired)?
      let _ = Pg.execute(conn, "UPDATE public.registry_templates SET status = 'retired'", [])?
      let removed = Pg.execute(conn, "DELETE FROM public.registry_live_versions", [])?
      assert_eq(removed, 2)
      Ok(version)
    end)?
  assert_eq(latest, 4)
  assert_eq(current_version(loader)?, latest)
  let new_key = expect_published(read_at(loader, 1, latest, Some(key))?, latest, retired)
  expect_cached(read_at(loader, 1, latest, Some(new_key))?, latest, new_key)
  expect_cached(read_at(loader, 2, latest, Some(foreign_key))?, latest, foreign_key)
  let rows = Pool.query(loader,
    "SELECT snapshot_version FROM public.loader_units WHERE shard_id = 1",
    [])?
  let saved_pin = case String.to_int(Map.get(List.head(rows), "snapshot_version")) do
    Some(version) -> version
    None -> return Err("load unit did not persist the registry pin")
  end
  assert_eq(saved_pin, pin)
  let replay = read_at(loader, 1, saved_pin, Some(new_key))?
  assert_eq(replay.as_of_snapshot, saved_pin)
  let _ = expect_published(replay, first, active)
  expect_empty(read_at(loader, 2, saved_pin, Some(foreign_key))?)
  assert_unscoped(loader)
end

fn run() -> Unit!String do
  let loader = Pool.open(Env.get("BIND_TEST_LOADER_URL", ""), 1, 1, 1000)?
  let outcome = case Pool.open(Env.get("BIND_TEST_WRITER_URL", ""), 1, 1, 1000) do
    Ok(writer) ->
      let checked = exercise(loader, writer)
      Pool.close(writer)
      checked
    Err(error) -> Err("could not open registry writer pool: #{error}")
  end
  Pool.close(loader)
  outcome
end

test("committed clocks, scoped bundle reuse, retirement and durable load-unit replay") do
  case run() do
    Ok(()) -> assert(true)
    Err(error) -> panic(error)
  end
end
