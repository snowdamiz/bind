# T3.1.6 pending GitHub connection

The in-app flow admits a random 32-byte state for the exact authenticated
session, actor, organization, and project. PostgreSQL stores only the state
hash and the existing session hash. State expires after ten minutes. A new
request for the same actor and project replaces the earlier request, including
one that already started the GitHub exchange.

## Caller contract

- In the start route, authenticate the Bind session, check Origin and CSRF,
  and bind the authorized project scope in the same transaction as
  `begin_github_connect(conn, project, session_token)`. Return the installation
  URL only after commit.
- In the callback, require the same session and call
  `claim_github_connect(pool, session_token, state)` before contacting GitHub.
  The database resolves the project from the one-time state. An empty claim
  gives no authority to exchange the code.
- After verifying the installation and repository subset through the user's
  GitHub token, call
  `finish_github_connect(pool, session_token, state, installation, repositories)`.
  It reauthenticates the session and consumes the claimed state in the same
  transaction as `github_record_verified_installation`. A refused or
  superseded claim gives no authority to publish a subset.

Both callback transactions check current owner or admin permission and
deletion authority. Revoking or rotating the Bind session removes its
pending rows. The trusted API has execution grants for the three state
functions. Direct access to the table or its scope helper is denied.
[Mesh adapter](../../lib/github_app/connect_state/github_connect_state.mpl) · [Installation authority](github-installation-authority.md)

The HTTP start and callback still need to compose the provider exchange and
the browser picker. The gate supplies verified repository responses as
synthetic data. GitHub recommends verifying the returned installation through
the user's access token. [GitHub installation callback guidance](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/about-the-setup-url)

## Native gate

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin python3 -B lib/github_app/connect_state/tests/verify.py
```

On Mesh `61f423a8` and PostgreSQL 17.11, six concurrent callbacks produced
one claim. A new start won a lock race against an older callback and prevented
the older subset from being recorded. The fixture also covered the second
session for the same user, a different admin, expiry during exchange, logout,
role changes, project deletion, exact bigint IDs, rollback, and migration
down and reapply.
