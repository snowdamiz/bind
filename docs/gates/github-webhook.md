# T3.1.4 GitHub webhook gate

`handle_github_webhook` checks the HMAC over the exact request bytes before decoding JSON. It records a delivery ID and calls `Jobs.enqueue_in` in the same PostgreSQL transaction. It returns 202 after commit. A repeated delivery ID skips enqueue, even after Mesh Jobs prunes its job and receipt.

The handler records delivery IDs for signed events that require no job, including ping and untracked pushes. The jobs carry event identifiers and routing hints. A pull request edit queues work when GitHub includes the previous base ref. [Pull request edited payload schema](https://github.com/octokit/webhooks/blob/main/payload-schemas/api.github.com/pull_request/edited.schema.json)

The `bind-github` namespace uses the `github` queue. Waiting sync jobs
coalesce on installation and repository. Waiting lifecycle jobs coalesce
on installation, with a separate key for terminal delete observations.
Pull request and deployment jobs keep their respective keys. A job
in execution permits a successor. Workers read current GitHub state
on each attempt. A coalesced `repo.sync` checks all tracked branches for
its installation and repository. The native gate verified that matching
repository IDs in two installations get separate jobs.
[Bind §11 webhook contract](../plan/11-github-app.md#jobs-read-state-from-the-api-not-from-the-webhook-payload)

## Reproduce the gate

Use Python 3, a local PostgreSQL installation, and the [pinned Mesh compiler and runtime](../mesh-pin.md). Set `PG_BINDIR` to select the PostgreSQL binaries and `MESHC` and `MESH_RT_LIB_PATH` to select a Mesh build. The gate reads Mesh's producer grants from `vendor/mesh`. Set `BIND_MESH_SOURCE` if the pinned source is in another checkout.

```sh
python3 lib/github_app/webhook/tests/verify.py
```

The gate builds the Mesh handler and makes HTTP requests over loopback with a disposable secret. It boots fresh PostgreSQL, and the handler uses the `bind_api` database role. On Apple Silicon with PostgreSQL 17.11, all 42 responses met the 10-second deadline. The slowest 202 took 6.5 ms. A forced PostgreSQL lock timeout produced the slowest response at 1,002.5 ms.

Eight concurrent requests with the same delivery ID created one job. A replay after handler restart and deletion of its old job and Jobs receipt created zero jobs. An immediate trigger failure inside enqueue and a deferred trigger failure at commit each left the delivery table, jobs, and Jobs receipts unchanged. Retrying that delivery ID committed one job.

## Deployment dependencies

The normal API mounts `POST /v1/webhooks/github` with `BIND_GITHUB_WEBHOOK=1`. Deliver the exact HMAC key bytes in `$CREDENTIALS_DIRECTORY/github_webhook_secret` through systemd. Each handler adopts the key in its request actor and emits a fixed log event for each rejected signature. Startup requires the delivery schema and the Mesh Jobs producer grants on the API database, plus execution access to `public.github_webhook_tracks_branch(bigint,bigint,text)`. Envoy sets an eight-second deadline. Activation still requires job consumers that reauthorize current repository grants. [Installation authority](github-installation-authority.md) · [Ingress gate](github-webhook-ingress.md)

The assembled listener gate ran 48 requests on pinned Mesh and PostgreSQL 17.11. It used the real delivery, Jobs and installation authority migrations. The fixture populated the repository link at the verified callback boundary. The gate covered the disabled endpoint, startup refusal, exact credential bytes, HMAC before scope lookup, retry on a lookup failure, prevention of new work after repository revocation, and atomic rollback and deduplication. [Assembled listener fixture](../../services/api/tests/verify_github_webhook.py)

```sh
python3 -B services/api/tests/verify_github_webhook.py
```

The pinned `Crypto.hmac_sha256_tag` accepts up to 64 KiB. The gate verifies 202 at that size and 413 at 64 KiB plus one byte. Reaching §11's 1 MiB ceiling requires a Mesh HMAC API that accepts larger messages.
