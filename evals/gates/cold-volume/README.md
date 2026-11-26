# Cold Volume Gate (`T0.3.12`)

Implements the reusable object-storage cold-volume configurations (**Cloudflare R2 `us` jurisdiction → OVHcloud US → Backblaze B2**) and the isolated local MinIO + ClickHouse `26.3.72.6` witness from plan §6, §14, §15, §16, and §21.

## Governance: Local Witness vs Live Provider Gate

- **Local MinIO witness (`--mode local-witness`):** Verifies ClickHouse 26.3 `hot_cold` storage policy, 60-day TTL relocation, cold-disk merges, local `s3_cold_cache` read misses/hits, mixed-project lightweight `DELETE` + `ALTER TABLE ... APPLY DELETED MASK`, credential-free full + incremental `BACKUP` and fresh-node `RESTORE`, and per-step S3 request counting.
- **Separately labeled & non-binding:** The local MinIO check **cannot** select a launch object-storage provider (`r2` / `ovh` / `b2`) and **cannot** change the §16 pricing or planning-vs-fallback decision.
- **Live provider execution (`--mode live --execute-live`):** Reserved for post-T0.4.1 staging runs with founder-provisioned buckets and `0600` systemd credential files. No live provider operations are executed by default or during tests.

## Security Rules

- Credentials are **never** stored in source files, templates, process arguments, SQL text, logs, or commits.
- Local witness runs generate ephemeral CSPRNG credentials per run inside a `0700` temporary directory, mount them read-only into MinIO (`MINIO_ROOT_*_FILE`) and ClickHouse (`<include_from>`), audit `system.query_log`, runner output, and generated reports for zero leaks, and delete all containers, volumes, and temp files on exit.
- Live runs load secrets strictly from `0600`/`0400` files (`--access-key-file` / `--secret-key-file`) and reject inline secret CLI flags.

## Commands

Run unit & security tests (zero live ops):

```bash
node --test evals/gates/cold-volume/test/config.test.mjs
```

Render and validate reusable provider ClickHouse XML configs (zero live ops, zero credentials):

```bash
node evals/gates/cold-volume/run.mjs --mode render-config --provider r2 --account-id exampleacct0123456789abcdef
node evals/gates/cold-volume/run.mjs --mode render-config --provider ovh --region us-east-va
node evals/gates/cold-volume/run.mjs --mode render-config --provider b2 --region us-east-005
```

Run the isolated local MinIO + ClickHouse 26.3 witness and update `docs/gates/cold-volume.md`:

```bash
node evals/gates/cold-volume/run.mjs --mode local-witness --write-report docs/gates/cold-volume.md
```
