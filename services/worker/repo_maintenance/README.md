# Repository maintenance

Build the filesystem binding before building the Mesh package with the
repository's pinned compiler.

```sh
services/worker/repo_maintenance/build-native.sh
meshc build services/worker/repo_maintenance/sweep --output .build/repo-sweep
```

The deployed sandbox worker sweeps published checkouts and abandoned tarball
stages under `BIND_SANDBOX_CHECKOUT_DIR` at startup and then hourly. The sandbox
service sets this to its encrypted, worker-owned mount directory.
`scripts/build-services` builds the filesystem binding before linking the
worker. The standalone `repo-sweep` command runs the same sweep and accepts
`--hourly` for independent use. [Sandbox gate](../../../docs/gates/github-checkout-sweep.md)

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

## Staged tarball admission

The sandbox worker calls `RepoCheckout.admit_authorized_tarball(root, target, receipt)`
with these inputs.

| Input | Caller requirement |
| --- | --- |
| `root` | The configured `BIND_SANDBOX_CHECKOUT_DIR`. The sandbox UID owns the private root, staging directory, attempt directory, and checkout. The directory layout stays on one local filesystem without mount overlays within the root. |
| `TarballAdmissionTarget` | The verified positive repository ID and lowercase 40-digit commit SHA. Keep live authority for the exact project, installation, ref, and durable job attempt fenced through the filesystem operation. |
| `StagedTarballReceipt` | The exact success receipt from the target's authorized launcher invocation on this host. The caller binds the receipt to that invocation and waits for the launcher to relinquish the stage before admission. The receipt carries the canonical decimal repository ID, commit SHA, invocation ID, and checkout directory name. |

The cache key is shared by projects linked to the same numeric repository.
The project and attempt fence supplies authority on every call, including
replay. The completed handoff supplies the receipt fields. Each reader
separately proves access to the repository and commit before using
`with_checkout`. Cache publishers preserve existing checkout and repository
positions. The sandbox worker and launcher control writes under the private
root.

Admission takes the same root lock as expiry and eviction. It checks the
receipt target, opens the expected directories without following links, and
checks that the attempt holds exactly one archive checkout. The checkout
tree must contain private directories and private, singly linked regular
files, all owned by the sandbox UID. Admission sets the publication mtime
and moves the verified directory into `<repository_id>/<commit_sha>`
with an exclusive rename.

| Result | Caller action |
| --- | --- |
| `TarballPublished` | This call installed the checkout. Take a reader lease before use. |
| `TarballAlreadyAvailable` | The shared cache had a checkout for the authorized key. This includes a replay after the stage was consumed. Take a reader lease before use. |
| `TarballRestageRequired` | The cache and usable stage are absent. Obtain a new authorized handoff. |
| `TarballAdmissionRetry` | The root lock was busy. Recheck authority and retry the same receipt. |
| `Err(message)` | A receipt, filesystem position, or operation failed. Recheck authority before retrying. The rename may already have succeeded if removal of the empty attempt failed. |

When a checkout already exists, admission moves a losing stage to a reserved
`.discarded-<checkout_directory>` name inside its own attempt before
removing any files. Replay can finish an interrupted removal, even after
the cache entry has expired. An interrupted publication can leave an empty
attempt, which the same receipt can remove. These are local process-recovery
semantics. Persistence across host loss depends on the filesystem.

Production composition must bind each receipt to its live durable attempt,
enforce the sandbox role, and qualify the authority fence for the duration
of validation, publication, and cleanup. Tree validation holds one directory
descriptor per nesting level and fails before publication if it runs out.

The launcher and extractor share an exclusive lease on the attempt directory.
Admission retries while the lease is held. Unclaimed stages expire after 24
hours. The sweeper skips active stages and moves expired stages to a reserved
name before removing files. A later sweep finishes interrupted removal. A
receipt for an expired stage returns `TarballRestageRequired` if the cache
also misses. [Tarball gate](../../../docs/gates/github-tarball.md)
