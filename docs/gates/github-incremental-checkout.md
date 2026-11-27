# T3.2.2 incremental checkout gate

Use Python 3 and the pinned Mesh compiler and runtime. Set `MESHC` and `MESH_RT_LIB_PATH` if the tools are outside the default paths. [Bind Mesh toolchain](../mesh-pin.md)

```sh
python3 lib/github_app/incremental/tests/verify.py
```

On Apple Silicon, the compiled Mesh driver sent one compare request and exactly three contents requests. All three used the full head SHA. The stub recorded zero requests for excluded paths, removed paths, and unchanged parent files. The driver checked the resulting bytes and confirmed that the parent still held its original files.

The gate checks fallback for force pushes, non-fast-forward comparisons, 300 compare entries, and more than 200 retained entries. It also checks a retry after a partial fetch and a cache miss that reads from the pinned head. [Bind §11 GitHub App contract](../plan/11-github-app.md#the-worker-gets-code-over-https-with-no-git-binary)

The incremental and archive readers retain `tsconfig.json` for path alias
resolution. The incremental fixture verifies one commit-pinned GET for a
changed config and zero reads for unrelated JSON or dependency configs.
[Bind §4 call graph](../plan/04-code-analysis.md)

`open_archive_checkout` points to `checkouts/<repository_id>/<sha>/` in the trusted cache. Pass the archive's top-level directory if the publisher kept it. `advance_checkout` returns an in-memory overlay and the affected paths. Reads reuse the parent files. Deletions and renames hide the old paths. [Native archive layout](../../native/mesh-archive/README.md)

The worker authorizes the installation and repository before using cached data. Its transport resolves the numeric IDs and sends bounded JSON GETs under the repository route with redirects disabled. The gate supplies that transport over loopback. The protected HTTP transport and worker integration are separate.
