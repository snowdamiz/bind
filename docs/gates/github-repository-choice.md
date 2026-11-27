# T3.1.6 GitHub repository choice

`Github.RepositoriesRoute.register_github_repository_routes(router, pool, origin)`
registers GET and POST at `/v1/projects/:project_id/github/repositories`.
GET takes an `installation_id` query parameter and lists the current actor's
verified repositories for that project and active installation. It includes the
verified default ref, nullable name and privacy metadata, and current link
status. POST takes only `installation_id` and `repo_ids`. Installation and
repository IDs use canonical decimal strings on both HTTP paths. A successful
POST returns the selected IDs in first-occurrence order, including repositories
that were already linked. Both routes require a current session and owner or
admin authority. POST also requires the app Origin, JSON and session CSRF.
The normal API registers both routes. [Assembled connection gate](github-app-connect.md#assembled-api)

The callback can pass `full_name` and `private` in each verified entry supplied
to `finish_github_connect`. Entries with only `repo_id` and `default_ref`
remain valid. A new link gets empty release refs. Reselecting an existing link
preserves its actor and release refs.

`link_github_repositories_in(conn, project_id, installation_id, repo_ids,
client_address, user_agent)` accepts integer IDs inside the caller's
authenticated and scoped transaction. The callback can use it for a verified
singleton. Selection validates the entire subset before writing. Each new link
writes a `repo.connect` audit entry and enqueues one scoped `repo.sync` via
`Jobs.enqueue_in` in the same transaction. The audit ID identifies that enqueue,
so a fresh link after unlink can enqueue again.

## Native gate

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin python3 -B services/api/tests/verify_github_repositories.py
```

The gate passed on Apple Silicon with Mesh `61f423a8` and PostgreSQL 17.11.
It registered the production handlers in a loopback router, passed synthetic
verified metadata through the native pending-connect API, and used the durable
Jobs schema under the real API producer role. It checked IDs beyond JavaScript's
safe-integer limit, including adjacent values and the signed bigint maximum,
the legacy SQL return shape, the closed POST body and browser request checks.
It refused bulk selection containing an ID from another actor or project
without writing any links, audit entries, or jobs.

A database trigger failed the second enqueue after observing the first. The
transaction rolled back both jobs, their receipts, the links, the new anchor,
and the audit writes. The gate discarded a committed HTTP response and retried
without adding work. Two concurrent relinks after unlink created one fresh
audit entry and one job. The gate also verified manager role changes, logout,
project deletion, installation suspension, repository removal and uninstall,
then ran the migration down and reapplied it with the audit history present.
The existing pending-connect and installation-authority gates passed separately.
