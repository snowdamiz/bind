# §11/T3.1 repo.sync GitHub read gate

Run the native fixture with the pinned Mesh compiler and runtime, Python 3,
a C compiler, and local PostgreSQL. [Bind Mesh toolchain](../mesh-pin.md)

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin \
  python3 -B services/worker/repo_sync/github/tests/verify.py
```

Passed on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`
and PostgreSQL 17.11. The fixture observed the exact GET paths and returned
heads for the default branch and a nested release branch with reserved URL
bytes and non-ASCII text. It checked adjacent IDs above `2^53`, a current
repository name, ref and SHA mismatches, duplicate fields, malformed and
oversized bodies, redirects, and unavailable results. PostgreSQL persisted
403 and 429 retry deadlines and deferred the branch request at the background
budget floor. The fixture removed its temporary binaries, database, and loopback
server. The existing DriftGithub gate also passed on the pin.

## Caller contract

`read_repo_sync_head(database_url, attempt, repository, tracked_ref, get)`
returns `GithubOutcome<RepoSyncRead<RepoSyncHead>>!String`. Supply a trusted
`RepositoryScope`, its matching `Background` attempt, and the canonical
`refs/heads/...` selected by the caller's tracked-branch authority. Only the
exact branch response supplies the commit SHA. `RepoSyncCurrent(head)` contains
the `CheckoutCommit`, the verified current `full_name`, the provider's
`default_ref` and `private` flag, and the requested `tracked_ref`.

`RepoSyncGithubGet` receives the same scope, an origin-relative path, and a
byte cap. Send one bounded GET with the matching repository grant, a timeout,
and redirects disabled. Preserve the status and headers for the governor. The
reader requests `/repositories/{id}` followed by
`/repositories/{id}/git/ref/heads/{branch}`. The numeric paths keep both reads
bound to the same repository even if its name changes. The canonical ref is
limited to 1,024 UTF-8 bytes and encoded before it enters the URL. The body
caps are 256 KiB for metadata and 32 KiB for the branch response.
[GitHub repository metadata](https://docs.github.com/en/rest/repos/repos?apiVersion=2026-03-10#get-a-repository) · [GitHub exact reference endpoint](https://docs.github.com/en/rest/git/refs?apiVersion=2026-03-10#get-a-reference)

- `RepoSyncRepositoryNotFound` and `RepoSyncBranchUnavailable(404)` identify the
  request that returned 404. A 404 can also mean that access is unavailable.
  `RepoSyncBranchUnavailable(409)` covers a conflict from the ref endpoint.
- `RepoSyncArchived` and `RepoSyncDisabled` come from verified metadata and
  stop the attempt before the ref request. `RepoSyncAccessUncertain` reports 401.
- `GithubReschedule(at)` carries the governor's UTC retry deadline in
  milliseconds. The governor treats 403 and 429 as retryable even when a 403
  body claims suspension. Installation state and link lifecycle stay with
  their own authority. [GitHub REST troubleshooting](https://docs.github.com/en/rest/using-the-rest-api/troubleshooting-the-rest-api)
- The error channel covers invalid inputs, redirects, other unexpected
  statuses, transport failures, and malformed or inconsistent success bodies.

## Worker integration

The fixture qualifies a single governor specialization. A disposable binary
with both this reader and `DriftGithub` compiled on the pin, then aborted with
a null-pointer panic after the two sync reads, before the drift request. Qualify
the final executable's governor calls together before enabling the handlers.
[DriftGithub gate](drift-github-read.md)

On November 27, 2026, three unauthenticated requests to GitHub with API
version `2026-03-10` returned 200 without following redirects. The numeric
metadata endpoint `/repositories/1296269` returned `octocat/Hello-World`.
The numeric and documented owner/name ref paths both returned the same
`refs/heads/master` and commit SHA. This checks the public route aliases.
[Documented ref endpoint](https://docs.github.com/en/rest/git/refs?apiVersion=2026-03-10#get-a-reference)

The worker still needs to wire target selection, protected Secret HTTP, and
publication fencing. Private-repository access with a scoped installation
token requires a live gate.
