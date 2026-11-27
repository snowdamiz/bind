from Session import authenticate_session

pub struct GithubConnectTarget do
  project_id :: Int
  org_id :: String
end

fn credential_bytes(value :: String) -> Bytes!String do
  if !Regex.is_match(~r/\A[0-9a-f]{64}\z/, value) do
    return Err("invalid_github_connect_credential")
  end
  Bytes.from_hex(value)
end

## Call within the transaction that authenticated the session, checked CSRF and set the project scope.
pub fn begin_github_connect(conn :: borrow PgConn,
  project :: Int,
  token :: String) -> String!String do
  let session = Crypto.sha256_hex(credential_bytes(token)?)
  let state = Result.map_err(Crypto.random_bytes(32),
    fn _ -> "github_connect_nonce_unavailable" end)?
  let rows = Pg.query(conn,
    """
    SELECT public.github_begin_pending_connect($1::bigint, decode($2, 'hex'), decode($3, 'hex')) AS admitted
    """,
    ["#{project}", session, Crypto.sha256_hex(state)])?
  case rows do
    [row] when Map.get(row, "admitted") == "t" -> Ok(Bytes.to_hex(state))
    _ -> Err("github_connect_scope_denied")
  end
end

fn bind_github_connect_user(conn :: borrow PgConn, token :: String) -> Unit!String do
  let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
  let _ = Pg.query(conn, "SELECT set_config('bind.user_id', $1, true)", [session.user_id])?
  Ok(())
end

fn connect_params(token :: String, state :: String) -> List<String>!String do
  Ok([Crypto.sha256_hex(credential_bytes(token)?), Crypto.sha256_hex(credential_bytes(state)?)])
end

## Resolve the target and claim the exact session-bound state before exchanging the code.
pub fn claim_github_connect(pool :: PoolHandle,
  token :: String,
  state :: String) -> Option<GithubConnectTarget>!String do
  let params = connect_params(token, state)?
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      bind_github_connect_user(conn, token)?
      let rows = Pg.query(conn,
        """
      SELECT project_id::text, org_id::text
      FROM public.github_claim_pending_connect(decode($1, 'hex'), decode($2, 'hex'))
      """,
        params)?
      if List.length(rows) == 0 do
        return Ok(None)
      end
      case rows do
        [row] ->
          let project = Option.ok_or(String.to_int(Map.get(row, "project_id")),
            "invalid_github_connect_project")?
          Ok(Some(GithubConnectTarget { project_id: project, org_id: Map.get(row, "org_id") }))
        _ -> Err("invalid_github_connect_claim")
      end
    end)
end

## Submit only the server-verified repository subset returned by the provider.
pub fn finish_github_connect_in_transaction(conn :: borrow PgConn,
  token :: String,
  state :: String,
  installation :: Int,
  repositories :: Json) -> Bool!String do
  let params = connect_params(token, state)? ++ ["#{installation}", Json.encode(repositories)]
  bind_github_connect_user(conn, token)?
  let rows = Pg.query(conn,
    """
      SELECT public.github_finish_pending_connect(decode($1, 'hex'), decode($2, 'hex'),
        $3::bigint, $4::jsonb) AS recorded
      """,
    params)?
  case rows do
    [row] ->
      case Map.get(row, "recorded") do
        "t" -> Ok(true)
        "f" -> Ok(false)
        _ -> Err("invalid_github_connect_receipt")
      end
    _ -> Err("invalid_github_connect_receipt")
  end
end

pub fn finish_github_connect(pool :: PoolHandle,
  token :: String,
  state :: String,
  installation :: Int,
  repositories :: Json) -> Bool!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) -> finish_github_connect_in_transaction(conn,
      token,
      state,
      installation,
      repositories) end)
end
