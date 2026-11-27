# T3.1.4 GitHub webhook gate

`handle_github_webhook` checks the HMAC over the exact request bytes before decoding JSON. It records a delivery ID and calls `Jobs.enqueue_in` in the same PostgreSQL transaction. It returns 202 after commit. A repeated delivery ID skips enqueue, even after Mesh Jobs prunes its job and receipt.

The handler records delivery IDs for signed events that require no job, including ping and untracked pushes. The jobs carry event identifiers and routing hints. A pull request edit queues work when GitHub includes the previous base ref. [Pull request edited payload schema](https://github.com/octokit/webhooks/blob/main/payload-schemas/api.github.com/pull_request/edited.schema.json)

The `bind-github` namespace uses the `github` queue. Waiting jobs coalesce on repository, repository and pull request number, deployment, or installation. An executing job permits a successor. Workers read current GitHub state on each attempt. A coalesced `repo.sync` checks the repository's tracked branches, since pushes to two branches can share a job. [Bind §11 webhook contract](../plan/11-github-app.md#jobs-read-state-from-the-api-not-from-the-webhook-payload)

## Reproduce the gate

Use Python 3, a local PostgreSQL installation, and the [pinned Mesh compiler and runtime](../mesh-pin.md). Set `PG_BINDIR` to select the PostgreSQL binaries and `MESHC` and `MESH_RT_LIB_PATH` to select a Mesh build. The gate reads Mesh's producer grants from `vendor/mesh`. Set `BIND_MESH_SOURCE` if the pinned source is in another checkout.

```sh
python3 lib/github_app/webhook/tests/verify.py
```

The gate builds the Mesh handler and makes HTTP requests over loopback with a disposable secret. It boots fresh PostgreSQL, and the handler uses the `bind_api` database role. On Apple Silicon with PostgreSQL 17.11, all 42 responses met the 10-second deadline. The slowest 202 took 6.5 ms. A forced PostgreSQL lock timeout produced the slowest response at 1,002.5 ms.

Eight concurrent requests with the same delivery ID created one job. A replay after handler restart and deletion of its old job and Jobs receipt created zero jobs. An immediate trigger failure inside enqueue and a deferred trigger failure at commit each left the delivery table, jobs, and Jobs receipts unchanged. Retrying that delivery ID committed one job.

## Deployment dependencies

Deployment wires `POST /v1/webhooks/github`, adopts the secret in the request actor, and supplies the signature rejection counter and a local tracked-branch lookup. Apply the delivery migration and initialize the Mesh Jobs schema and producer grants before serving. Use an ingress deadline to cover transport stalls. The gate exercises the local handler and PostgreSQL lock timeout.

The pinned `Crypto.hmac_sha256_tag` accepts up to 64 KiB. The gate verifies 202 at that size and 413 at 64 KiB plus one byte. Reaching §11's 1 MiB ceiling requires a Mesh HMAC API that accepts larger messages.
