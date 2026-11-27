# T6.2 app profile gate

**PASS** on macOS arm64 with PostgreSQL 17.11 and Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`. The gate created a synthetic Git repository and published its index snapshot in a disposable database. The trusted worker ran the actual Jobs handler and guarded, metered fast-tier transport against a loopback HTTP provider.

The demo profile described checkout and order management for small online shops. PostgreSQL stored `ecommerce`, `transactional`, and the entities `customer` and `order`.

- The guarded request used the first 6,000 README characters before redaction, selected npm and Swift package metadata, and 100 indexed route paths. The email seed was masked before evidence storage and dispatch. The fallback used the first 50 ranked path values and suppressed unsafe values and duplicates.
- Repeated observations and a route-only commit created zero new jobs and provider requests. A README edit after the prompt prefix and a manifest dependency version change each dispatched once. A second linked repository with identical content dispatched independently.
- A reply with an extra property failed validation. One durable retry published valid output.
- Two worker processes completed jobs out of order. The held reply from the older source left the newer profile intact. A reply from an expired lease could not publish, and the recovered attempt published under its new lease. A cancelled lease could not publish.
- Project scoping hid profiles from the other tenant. Unlink removed the derived data, relink invalidated the old observation cursor, and opt-out removed the saved profile and queued evidence.

The gate observed 11 requests to the synthetic provider. It stopped its worker processes, its provider, and its private PostgreSQL cluster, and removed the temporary files.

## Reproduce

Use the [pinned Mesh compiler](../mesh-pin.md), Python 3.12 or later, Git, and PostgreSQL 17 binaries. Run from the Bind checkout.

```sh
MESHC_BIN=/path/to/meshc PG_BINDIR=/path/to/postgresql/bin \
  python3 services/worker/dashboard/app_profile/tests/verify.py
```

## Integration

The trusted worker starts the `bind-app-profile` Jobs runner when configured with `BIND_APP_PROFILE_DATABASE_URL_FILE`. That database holds both the Bind tables and the Jobs schema. The worker needs the Jobs producer and worker grants, the `openrouter_api_key` credential, and a metering limit for `dashboard.app_profile`. Set `BIND_APP_PROFILE_FAST_ENDPOINTS` to the approved comma-separated endpoint slugs and `BIND_APP_PROFILE_RESERVED_NUSD` to the per-call cost ceiling across those endpoints.

The parent has a webhook enqueue for `repo.sync` and the checkout and index interfaces. The repo-connect and sync handler still needs to call `begin_profile_observation` before it resolves the current branch head, then `observe_app_profile` with the authorized pinned checkout, published index, and project model-processing decision. If an observation is superseded, it must resolve the head again before retrying. The project settings path needs to call `disable_app_profile` when consent is revoked. To enable the fallback in production, supply the ranked PII-none `url.path` values from the project statistics reader. The gate supplied those values through the worker package's callback.
