from GithubProvider import VerifiedGithubIdentity
from OauthPolicy import identity_consistent, single_identity_write

pub fn resolve_github_user(conn :: borrow PgConn, identity :: VerifiedGithubIdentity) -> (String, Bool)!String do
  # GitHub sign-ins take the subject lock first. Any identity writer that can
  # claim a verified email takes the same address lock before matching it.
  let _ = Pg.query(conn,
    "SELECT pg_advisory_xact_lock(1112491079, hashtext($1))::text", [identity.subject])?
  let _ = Pg.query(conn,
    """SELECT pg_advisory_xact_lock(1112491080, hashtext(lower($1 COLLATE "C")))::text""",
    [identity.email])?
  let subjects = Pg.query(conn,
    "SELECT user_id::text AS user_id FROM public.identities WHERE provider = 'github' AND subject = $1",
    [identity.subject])?
  let addresses = Pg.query(conn,
    """
    SELECT DISTINCT user_id::text AS user_id FROM public.identities
    WHERE email_verified AND lower(email COLLATE "C") = lower($1 COLLATE "C")
    """,
    [identity.email])?

  let user_id = case (subjects, addresses) do
    ([subject], [address]) ->
      let user_id = Map.get(subject, "user_id")
      if !identity_consistent(user_id == Map.get(address, "user_id")) do
        return Err("verified email belongs to a different user")
      end
      user_id
    ([subject], []) -> Map.get(subject, "user_id")
    ([], [address]) -> Map.get(address, "user_id")
    ([], []) ->
      let users = Pg.query(conn,
        "INSERT INTO public.users (display_name) VALUES (nullif($1, '')) RETURNING id::text AS user_id",
        [identity.display_name])?
      Map.get(List.head(users), "user_id")
    _ -> return Err("ambiguous verified identity")
  end

  let affected = Pg.execute(conn,
    """
    INSERT INTO public.identities (provider, subject, user_id, email, email_verified)
    VALUES ('github', $1, $2::uuid, $3, true)
    ON CONFLICT (provider, subject) DO UPDATE SET email = EXCLUDED.email, email_verified = true
    WHERE identities.user_id = EXCLUDED.user_id
    """,
    [identity.subject, user_id, identity.email])?
  if single_identity_write(affected) do
    Ok((user_id, List.length(subjects) == 0))
  else
    Err("GitHub subject belongs to a different user")
  end
end
