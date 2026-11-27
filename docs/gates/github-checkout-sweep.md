# T3.2.3 sandbox checkout sweep

The deployed `worker` starts the hourly checkout task with
`BIND_WORKER_ROLE=sandbox` and a configured `BIND_SANDBOX_CHECKOUT_DIR`.
The Ansible sandbox unit sets the directory on the encrypted worker volume.
The task runs immediately and uses a monotonic one-hour interval between
starts. It uses UTC for the strict 24-hour cutoff. A conflicting lease
keeps a checkout available to its reader until a later sweep. Interrupted
removals resume from the existing tombstone. The worker waits for the task
when it receives a shutdown signal. [Sandbox unit](../../infra/config/roles/bind_services/templates/bind-worker-sandbox.service.j2) · [Checkout implementation](../../services/worker/repo_maintenance/README.md)

`scripts/build-services` builds the native checkout binding before the
worker. The task runs with the sandbox process's filesystem permissions.
There is no separate credential or database setting.

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin \
  python3 -B services/worker/repo_maintenance/tests/verify.py --worker
```

The native gate passed on Apple Silicon with Mesh `61f423a8` and
PostgreSQL 17.11. The bundled worker served its health endpoint, swept
expired entries under the sandbox role, and preserved a fresh checkout
and a reader's held lease. After the lease ended, a worker restart swept
the old checkout. The trusted worker left the fixture cache intact, and
all workers exited cleanly on SIGTERM. The standalone hourly entrypoint,
strict 24-hour cutoff, native eviction, and rate budget gates passed.
The fixture exercises the startup and restart sweeps. The recurring
interval is set in the worker. All test trees and processes were removed.

The `--worker` gate links the complete worker. Build
`native/mesh-rs256` first, or set `BIND_RS256_PACKAGE` to an existing
build for the matching Rust and Mesh toolchain. The combined worker
passed the GitHub redelivery, app profile, alert email, and dashboard
Jobs gates. [Trusted redelivery gate](github-redelivery-activation.md)
