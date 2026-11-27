from Dashboard.Revisions.Revert import DashboardRevert, revert_dashboard_revision
from Dashboard.Revisions.RevertOrder import inverse_order

fn apply_revert(pool :: PoolHandle,
  scope :: Int,
  project :: Int,
  head :: Int,
  target :: Int,
  validate :: Fun(String) -> String!String) -> Int!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{scope}"])?
      revert_dashboard_revision(conn,
        DashboardRevert {
          project_id: project,
          expected_head: head,
          target_revision: target,
          actor_kind: "user",
          actor_id: "user_revert"
        },
        validate)
    end)
end

fn connect() -> PoolHandle do
  case Pool.open(Env.get("BIND_DASHBOARD_REVERT_TEST_URL", ""), 1, 2, 1000) do
    Ok(pool) -> pool
    Err(error) -> panic(error)
  end
end

fn unexpected_validation(_snapshot :: String) -> String!String do
  Err("unexpected validation")
end

fn approve(snapshot :: String) -> String!String do
  let _ = Json.parse(snapshot)?
  Ok(snapshot)
end

test("reverts an agent revision after unrelated edits and checks the authorized expected head") do
  let pool = connect()
  assert_eq(apply_revert(pool, 1, 1, 2, 2, unexpected_validation),
    Err("dashboard_revert_stale_head"))
  assert_eq(apply_revert(pool, 1, 1, 3, 4, unexpected_validation),
    Err("dashboard_revert_not_found"))
  assert_eq(apply_revert(pool, 1, 2, 4, 4, unexpected_validation),
    Err("dashboard_revert_not_found"))
  assert_eq(apply_revert(pool,
      1,
      1,
      3,
      2,
      fn snapshot do
        approve(snapshot)?
        Err("rejected by caller validator")
      end),
    Err("rejected by caller validator"))
  assert_eq(apply_revert(pool, 1, 1, 3, 2, approve), Ok(4))
  Pool.close(pool)
end

test("rejects edits to the same field, removal of an edited ID, and new dependent references") do
  let pool = connect()
  assert_eq(apply_revert(pool, 3, 3, 3, 2, unexpected_validation),
    Err("dashboard_revert_conflict /items/a/title"))
  assert_eq(apply_revert(pool, 4, 4, 3, 2, unexpected_validation),
    Err("dashboard_revert_conflict /items/a"))
  assert_eq(apply_revert(pool, 7, 7, 3, 2, unexpected_validation),
    Err("dashboard_revert_conflict /pages/sales/sections/late/items/new (missing item)"))
  Pool.close(pool)
end

test("reverting the first publication creates an empty live dashboard") do
  let pool = connect()
  assert_eq(apply_revert(pool, 5, 5, 1, 1, approve), Ok(2))
  Pool.close(pool)
end

fn publish_during_validation(pool :: PoolHandle) -> Unit!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.query(conn, "SET LOCAL bind.project_id = '6'", [])?
      let _ = Pg.query(conn,
        """
      SELECT public.dashboard_publish_revision(6, 2, snapshot || '{"concurrent": true}'::jsonb,
        'user', 'user_other', 'manual_edit', 'Won the publication race', '[]')
      FROM public.dashboard_revisions WHERE project_id = 6 AND revision = 2
      """,
        [])?
      Ok(())
    end)
end

test("publication rejects a head advanced during validation") do
  let pool = connect()
  assert_eq(apply_revert(pool,
      6,
      6,
      2,
      2,
      fn snapshot do
        publish_during_validation(pool)?
        approve(snapshot)
      end),
    Err("dashboard_revert_stale_head"))
  Pool.close(pool)
end

test("reverses the target order while keeping a later independent reorder") do
  assert_eq(inverse_order("/items",
      ["a", "b", "c", "d"],
      ["b", "a", "c", "d"],
      ["b", "a", "d", "c"]),
    Ok(["a", "b", "d", "c"]))
  assert_eq(inverse_order("/items", ["a", "b"], ["b", "a"], ["b", "c", "a"]),
    Err("dashboard_revert_conflict /items (order)"))
  assert_eq(inverse_order("/items", ["a", "b"], ["b", "a"], ["a", "b"]),
    Err("dashboard_revert_conflict /items (order)"))
end
