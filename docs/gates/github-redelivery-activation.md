# T3.1.5 trusted GitHub redelivery activation gate

The trusted worker registers one `github.redeliver` schedule every 15 minutes in `Etc/UTC`. Jobs runs each attempt in a fresh process in the `bind-github-redelivery` namespace and the `github_redelivery` queue. The queue has one slot, and a cron tick reuses an incomplete job.

An attempt scans up to four pages. In the application database, the worker commits the next cursor after each page. A failed page and a restarted worker resume from the saved cursor. The worker clears the cursor at the end of the list. It starts at the newest page if the saved cursor has gone a day without advancing.

For a provider pause, the worker saves the latest applicable time from `Retry-After` and `X-RateLimit-Reset`. The worker accepts seconds and HTTP dates in `Retry-After`. If neither header supplies a delay, the worker waits 15 minutes. A pause snoozes the Jobs attempt. A GET timeout uses the Jobs retry budget and preserves the cursor.

## Reproduce the gate

Use PostgreSQL 17, Python 3, OpenSSL, a C compiler, the pinned Mesh toolchain, and the matching built `mesh-rs256` package. Set `BIND_RS256_PACKAGE` to reuse the native package from another checkout, or run `native/mesh-rs256/build-native.sh` in this checkout. Set `MESHC`, `MESH_RT_LIB_PATH`, `PG_BINDIR`, and `BIND_MESH_SOURCE` when the compiler, runtime, PostgreSQL binaries, or Mesh source are outside their usual paths. [Mesh pin](../mesh-pin.md) · [RS256 build](../../native/mesh-rs256/README.md)

```sh
python3 services/worker/tests/github_redelivery/verify.py
```

The gate passed on Apple Silicon with PostgreSQL 17.11 and the unfiltered `per_page=30` reader from `c83d668`. The fixture assembled the worker from `services/worker/mesh.toml` and backdated the schedule cursor so the real Jobs cron made a UTC occurrence due. It also exercised the sandbox and disabled modes, rejected an arbitrary API origin, and rejected application credentials for `bind_api`.

The signed inbox returned 503 for the original push. The loopback provider listed it with a null status, verified the worker's RS256 JWT, and saw the committed reservation before accepting the POST. Replay through the signed inbox produced one delivery row, one `repo.sync` job, and one Jobs receipt. That job and the two due jobs outside the redelivery claim scope had zero claims.

The same run verified a saved pause across restart, live credential rereads, a retryable GET timeout, continuation after four completed pages, and cursor reset at the end of the list. The app-profile, alert worker, and drift staged-spec fixtures also passed. [Activation fixture](../../services/worker/tests/github_redelivery/verify.py) · [Reader gate](github-redelivery.md)

## Operator configuration

Deploy the worker with `mesh-rs256` linked. The standard `scripts/build-services` build generates the native package. Apply the webhook inbox, redelivery reservation, and `20261127170201_github_redelivery_cursor` migrations to the application database before activation.

Set `BIND_WORKER_ROLE=trusted`, `BIND_GITHUB_REDELIVERY_ENABLED=1`, and `BIND_GITHUB_APP_CLIENT_ID` to the registered GitHub App client ID. Leave `BIND_GITHUB_REDELIVERY_ORIGIN` unset in production to use `https://api.github.com`. The origin override accepts IPv4 loopback HTTP for the fixture.

Deliver these files to the trusted worker's `CREDENTIALS_DIRECTORY`.

| File | Contents |
| --- | --- |
| `github_app_private_key_pem` | The managed App private key, up to 8 KiB. |
| `github_redelivery_database_url` | The application write database URL as `bind_worker`. The role executes `reserve_github_redelivery` and can read and update the cursor. |
| `github_redelivery_queue_database_url` | A URL for the trusted principal in a dedicated Jobs database initialized with the pinned `Jobs.migrate`. The principal needs Jobs queue configuration, schedule registration and ticking, enqueue, claim, recovery, and settlement authority. The gate uses the owner of the dedicated Jobs database. |

Production activation still needs the client ID and opt-in in the trusted unit, credential delivery for the two database URLs, a migrated Jobs database, and a deployed worker. Keep these inputs on the trusted worker. The existing managed key is already assigned to that unit.

An HTTP 413 persists the GUID, event, and any repository ID in `public.github_redeliveries`. The fixture verifies that the worker spends zero redelivery attempts for that row. Recovery still needs a consumer that resolves current repository and installation authority and enqueues idempotent reconciliation work. A row without a repository ID needs another source of routing authority. The daily `github.reconcile` job is separate work.
