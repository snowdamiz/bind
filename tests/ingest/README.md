# SDK batch HTTP fixture

From the checkout root, run with the pinned Mesh toolchain, PostgreSQL
(`initdb`, `pg_ctl` and `psql`) and the Rust/C toolchain for `mesh-codec`.

```sh
MESHC="$PWD/.build/toolchain/bin/meshc" tests/ingest/run.py
```

The runner applies the accounts and ingest migrations to a disposable
PostgreSQL cluster. The Mesh HTTP server reads the key table as
`bind_gateway` under row-level security and uses a fixture sink that
records each batch in a temporary file. The default run links the T1.2.1
gzip codec. Pass `--plain` to exercise the HTTP and PostgreSQL path with
an explicit decoder adapter that reports gzip as unavailable.

For gateway integration, pass the production `PgKeySnapshot`, the
grouped sink's `DurableSink` implementation and `Bindings.Codec.gzip_decode`
to `Ingest.register_batch_route`. The database session needs `SELECT` on
`key_id`, `key_hash`, `project_id`, `env` and `service` in
`public.ingest_keys`. Return `Ok(Committed)` only after the batch has a
durable receipt. The adapter supplies scrubbed records, the canonical
batch UUID, the authenticated key grant, the SDK drop count and the wire
byte count.

The SDK endpoint rejects a malformed batch as a unit. Its per-record
size check uses compact JSON. The scrubber uses the catalog's ingest
policy and literal masks. Per-project rule loading and keyed pseudonyms
require the redaction settings and key storage described in §14.
