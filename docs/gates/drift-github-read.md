# T9.1 GitHub drift read gate

Run from the Bind checkout with Python 3, a C compiler, local PostgreSQL, and the pinned Mesh compiler and runtime. The gate builds the Mesh driver and its checkout filesystem dependency in a temporary directory. It starts a private PostgreSQL cluster and a loopback HTTP server. [Bind Mesh toolchain](../mesh-pin.md)

```sh
MESHC=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
PG_BINDIR=/path/to/postgresql/bin \
python3 services/worker/drift/github/tests/verify.py
```

Passed on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and PostgreSQL 17.11. The fixture checked every request and every returned file at the 3,000-file cap. It also checked rename history, fork identity, compare fallback, and closure or revision changes at admission, after paging, and before publication. Malformed, oversized, incomplete, inconsistent, redirected, and wrong-repository replies failed closed. PostgreSQL confirmed the background budget floor and persisted retry windows for 403 and 429 responses.

## Worker contract

- `read_drift_pull(database_url, attempt, pull, get)` returns `GithubOutcome<DriftPullResult<DriftSnapshot>>!String`. Supply the authorized `RepositoryScope`, the pull number, and the matching `Background` attempt. Jobs from the webhook pass `expected_head: None` because their payload carries only IDs. The first GitHub response pins the head for the rest of the attempt and the publication recheck. An attempt with a known head supplies it as `Some(sha)`. `DriftGithubGet` sends one bounded repository-relative GET using that grant, disables redirects, and returns the full `HttpResponse` with headers. Each read uses the existing installation slot, pacing, and budget policy. [Attempt contract](../../services/worker/repo_maintenance/README.md)
- `DriftCurrent(snapshot)` contains pinned head and base revisions, an optional merge base, and the ordered changed-file list. Every rename carries its validated `previous_filename`. File-page counts and pagination links must agree with pull metadata. Requests use locally constructed paths. A compare `404` on both requested pages yields an absent merge base. The caller needs a verified merge base before using base call-site data. [GitHub pull request endpoints](https://docs.github.com/en/rest/pulls/pulls?apiVersion=2026-03-10) · [Compare two commits](https://docs.github.com/en/rest/commits/commits?apiVersion=2026-03-10#compare-two-commits) · [Pagination](https://docs.github.com/en/rest/using-the-rest-api/using-pagination-in-the-rest-api?apiVersion=2026-03-10)
- `recheck_drift_pull(database_url, attempt, snapshot.fence, get)` reads fresh metadata under the same installation budget immediately before publication. Only `GithubComplete(DriftCurrent(()))` confirms the fence. `DriftClosed`, `DriftSuperseded`, and `DriftChanged` stop the current result. `GithubReschedule(at)` supplies a UTC retry deadline in milliseconds. Publication still needs its own durable job fence. [Bind drift workflow](../plan/11-github-app.md#drift-analysis-runs-on-every-pull-request-with-read-access-only)

The loopback qualifies this package with one `run_github_attempt` specialization. On the pinned compiler, using separate specializations for read and recheck cleared the PostgreSQL handle before close. Both calls share one specialization here. Qualify the composed worker executable if it adds another specialization.
