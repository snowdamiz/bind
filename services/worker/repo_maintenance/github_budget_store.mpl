from GithubBudgetPolicy import (
  GithubWork,
  GithubWindow,
  GithubObservation,
  next_eligibility,
  observation_remaining
)

struct BudgetRow do
  remaining :: Int
  reset_ms :: Int
  retry_ms :: Int
  observation_version :: Int
end deriving(Row)

pub type RequestAdmission do
  RequestDeferred(Int)
  RequestAdmitted(Int, Int)
end

pub fn take_installation_slot(conn :: borrow PgConn, installation :: Int) -> Bool!String do
  for slot in [0, 1, 2, 3] do
    let rows = Pg.query(conn,
      "SELECT pg_try_advisory_lock(hashtextextended('bind.github.slot:' || $1 || ':' || $2, 0)) AS held",
      ["#{installation}", "#{slot}"])?
    case rows do
      [row] when Map.get(row, "held") == "t" -> return Ok(true)
      [_] -> ()
      _ -> return Err("invalid GitHub installation slot result")
    end
  end
  Ok(false)
end

pub fn admit_request(conn :: borrow PgConn,
  installation :: Int,
  work :: GithubWork,
  now_ms :: Int) -> RequestAdmission!String do
  Pg.begin(conn)?
  let result = admit_locked(conn, installation, work, now_ms)
  case result do
    Ok(_) ->
      case Pg.commit(conn) do
        Ok(_) -> result
        Err(error) ->
          let _ = Pg.rollback(conn)
          Err(error)
      end
    Err(_) ->
      let _ = Pg.rollback(conn)
      result
  end
end

fn admit_locked(conn :: borrow PgConn,
  installation :: Int,
  work :: GithubWork,
  now_ms :: Int) -> RequestAdmission!String do
  let key = "#{installation}"
  let default_reset = "#{now_ms + 3600000}"
  let _ = Pg.execute(conn,
    """
    INSERT INTO public.github_budget (installation_id, remaining, reset_ms)
    VALUES ($1::bigint, 5000, $2::bigint)
    ON CONFLICT DO NOTHING
    """,
    [key, default_reset])?
  let _ = Pg.execute(conn,
    """
    UPDATE public.github_budget
      SET remaining = 5000, reset_ms = $3::bigint, reported_remaining = NULL
    WHERE installation_id = $1::bigint AND reset_ms <= $2::bigint
    """,
    [key, "#{now_ms}", default_reset])?
  let rows = Pg.query_as(conn,
    """
    SELECT remaining, reset_ms, retry_ms, observation_version
    FROM public.github_budget WHERE installation_id = $1::bigint FOR UPDATE
    """,
    [key],
    BudgetRow.from_row)?
  let row = case rows do
    [row] -> row?
    _ -> return Err("GitHub budget row missing")
  end
  let eligible = next_eligibility(now_ms,
    work,
    GithubWindow { remaining: row.remaining, reset_ms: row.reset_ms, retry_ms: row.retry_ms })
  if eligible > now_ms do
    return Ok(RequestDeferred(eligible))
  end
  let _ = Pg.execute(conn,
    """
    UPDATE public.github_budget SET remaining = remaining - 1
    WHERE installation_id = $1::bigint
    """,
    [key])?
  Ok(RequestAdmitted(row.reset_ms, row.observation_version))
end

pub fn refund_not_modified(conn :: borrow PgConn,
  installation :: Int,
  reset_ms :: Int,
  version :: Int) -> Unit!String do
  # An observation published since admission may already include the credit.
  let _ = Pg.execute(conn,
    """
    UPDATE public.github_budget SET remaining = remaining + 1
    WHERE installation_id = $1::bigint AND reset_ms = $2::bigint AND observation_version = $3::bigint
    """,
    ["#{installation}", "#{reset_ms}", "#{version}"])?
  Ok(())
end

pub fn publish_budget(conn :: borrow PgConn,
  installation :: Int,
  now_ms :: Int,
  observed :: Option<GithubObservation>,
  retry_ms :: Int) -> Unit!String do
  let (remaining, reset, projected) = case observed do
    Some(value) when value.reset_ms > now_ms -> (value.remaining,
      value.reset_ms,
      observation_remaining(value))
    _ -> (0, 0, 0)
  end
  if retry_ms > 0 do
    let _ = Pg.execute(conn,
      """
      UPDATE public.github_budget SET retry_ms = greatest(retry_ms, $2::bigint)
      WHERE installation_id = $1::bigint
      """,
      ["#{installation}", "#{retry_ms}"])?
    ()
  end
  if reset == 0 do
    return Ok(())
  end
  # On bootstrap, a larger reported quota can raise the estimate. Charge
  # every provisional debit against it to cover calls that were still in flight.
  let _ = Pg.execute(conn,
    """
    UPDATE public.github_budget SET
      remaining = CASE
        WHEN reported_remaining IS NULL AND $2::bigint > 5000 THEN greatest(0, $2::bigint - (5000 - remaining))
        ELSE least(remaining, $4::bigint)
      END,
      reset_ms = $3::bigint,
      reported_remaining = $2::bigint,
      observation_version = observation_version + 1
    WHERE installation_id = $1::bigint AND (reported_remaining IS NULL OR $3::bigint >= reset_ms)
    """,
    ["#{installation}", "#{remaining}", "#{reset}", "#{projected}"])?
  Ok(())
end
