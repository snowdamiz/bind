# Use the trusted-worker tarball client

Build the native archive on the same host and target as the consuming Mesh
binary. The script writes the ABI 1 manifest with the archive's SHA-256.
Run it before compiling the consumer with Bind's pinned Mesh compiler.
[Bind Mesh pin](../../../../docs/mesh-pin.md)

```sh
lib/github_app/tarball/client/build-native.sh
```

Add this dependency to a consumer manifest in `services/worker/`. Adjust the
relative path if the consumer has its own nested package.

```toml
[dependencies]
bind-github-tarball-client = { path = "../../lib/github_app/tarball/client" }
```

After you wire the client into the worker, run the service build with the same
compiler and runtime.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a scripts/build-services
```

Import `request_tarball_checkout`, `VerifiedTarballRedirect`, `TarballTarget`,
and `tarball_socket_config` from `TarballClient`. Construct
`VerifiedTarballRedirect { location: location }` only after the scoped GitHub
response has status 302 and exactly one Location header. Pass the authorized
`TarballTarget { repository_id, owner, repository_name, commit_sha }` from
the same request. Keep the Location in memory for this call.
[Launcher caller contract](../../../../docs/gates/github-tarball.md#caller-contract)

Use `tarball_socket_config()` for the systemd-owned socket at
`/run/bind-worker-tarball.sock`. Pass only a trusted, host-configured socket
path. The default connect, write, read, and total deadlines are 5, 4, 155, and
160 seconds respectively. You can lower the positive deadlines with
`TarballSocketConfig` for a local fixture. The call synchronously waits for a
receipt and EOF.

Use the typed `TarballHandoffReceipt` to identify the staged checkout. The
receipt contains the exact repository ID and commit SHA, plus the launcher
attempt ID and checkout directory name. Sandbox-side publication owns
authority and directory checks before cache admission. Handle
`TarballHandoffError` as a closed type. A `TarballLauncherRejected` value
contains one of the fixed launcher failures. Errors carry only typed variants.

Run the local gate with Python 3.10 or later and Bind's pinned compiler and
runtime. It builds the client in a temporary directory. The real launcher
runs with a stub extractor. Synthetic peers exercise fragmented replies,
invalid receipts, and stalled connections.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
    python3 -B lib/github_app/tarball/client/tests/verify.py
```

The gate passed on Apple Silicon and Linux x86-64 with Mesh `61f423a8`.
