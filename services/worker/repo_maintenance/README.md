# Repository maintenance

Build the filesystem binding before building the Mesh package with the
repository's pinned compiler.

```sh
services/worker/repo_maintenance/build-native.sh
meshc build services/worker/repo_maintenance/sweep --output .build/repo-sweep
```

Run `.build/repo-sweep --hourly /absolute/path/to/checkouts` on each worker
that owns a checkout cache. It sweeps immediately and every hour afterwards.
Omit `--hourly` when running the one-shot command from a host scheduler.
The worker health executable and deployment configuration have no launcher
for this process yet.

The root must exist and be owned by the worker UID. Use a real absolute path
with no symlink components. Publish completed checkouts at
`<repository_id>/<lowercase_sha>` with the directory mtime set at publication.
Publishers must leave existing repository directories and admitted checkouts
in place. Attempts use `with_checkout` for the entire period they use the
path. A miss can be fetched again. Expiry claims the directory exclusively,
moves it to a reserved `.expired-<sha>` position, then unlinks entries relative
to open directories. A later sweep resumes any interrupted removal.

Fetch handlers can use `run_github_attempt` with one HTTP call per request thunk,
including the token request. Each attempt uses a dedicated PostgreSQL session.
Apply the `github_budget` migration before starting callers. A
`GithubReschedule` carries the UTC deadline for the durable job to resume.
The fixture uses fake response headers and a fake clock to exercise this
contract with no network calls beyond its disposable local database.

```sh
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgresql/bin \
    python3 services/worker/repo_maintenance/tests/verify.py
```
