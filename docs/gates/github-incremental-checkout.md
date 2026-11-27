# T3.2.2 incremental checkout gate

Use Python 3, Rust 1.99.0, and the pinned Mesh compiler and runtime. The gate builds the Git blob native binding in a temporary directory. Set `MESHC` and `MESH_RT_LIB_PATH` if the Mesh tools are outside the default paths. [Bind Mesh toolchain](../mesh-pin.md)

```sh
python3 -B lib/github_app/incremental/tests/verify.py
```

On Apple Silicon, the compiled Mesh driver sent one compare request and exactly three contents requests. All three used the full head SHA. The stub recorded zero requests for excluded paths, removed paths, and unchanged parent files. The driver checked the resulting bytes and confirmed that the parent still held its original files.

The gate accepted the known empty Git blob and a binary Git blob containing NUL and `0xff`. It rejected missing, negative, fractional, non-integer, overflowing, and inconsistent sizes. After a valid first response, a second response with the expected SHA and same-length forged bytes returned `ContentsIdentityMismatch`. The driver made no third fetch, returned no `Updated` checkout, and left no head checkout on disk. A pinned Contents cache miss also rejected forged bytes.

The gate checks fallback for force pushes, non-fast-forward comparisons, 300 compare entries, and more than 200 retained entries. It also checks a retry after a partial fetch and a cache miss that reads from the pinned head. [Bind §11 GitHub App contract](../plan/11-github-app.md#the-worker-gets-code-over-https-with-no-git-binary)

The incremental and archive readers retain `tsconfig.json` for path alias
resolution. The incremental fixture verifies one commit-pinned GET for a
changed config and zero reads for unrelated JSON or dependency configs.
[Bind §4 call graph](../plan/04-code-analysis.md)

`open_archive_checkout` points to `checkouts/<repository_id>/<sha>/` in the trusted cache. Pass the archive's top-level directory if the publisher kept it. `advance_checkout` returns an in-memory overlay and the affected paths. Reads reuse the parent files. Deletions and renames hide the old paths. [Native archive layout](../../native/mesh-archive/README.md)

## Commit-pinned tree reads

`GithubTree.read_commit_tree` resolves the root tree from the exact Git commit. `read_tree` reads that cursor with `RecursiveTree` or `DirectTree`. Each complete result sorts repository-relative paths and returns the object SHA and kind. Regular files also carry the exact byte size. A recursive response that GitHub marks truncated yields no entries. Retry with `DirectTree` and persist each returned directory's path and SHA for the next read. The caller owns the attempt and total traversal budgets. [Git commit API](https://docs.github.com/en/rest/git/commits#get-a-commit) · [Git tree API](https://docs.github.com/en/rest/git/trees#get-a-tree)

Use the same authorized `RepositoryTransport` for the tree and any subsequent file fetch. The tree reader enforces a 256 KiB commit response limit and an 8 MiB tree response limit. It checks GitHub's exact SHA and completeness fields. The loopback gate verifies a truncated reply, direct child reads, malformed or inconsistent entries, and a 10,000-entry listing. Symlink and submodule entries carry their own kinds and are ineligible for source reads.

`read_verified_checkout_file` takes the path, blob SHA, and byte size from the inventory. The caller holds a lease for the private archive cache. A matching cached file needs no request. Missing or mismatched cached bytes trigger one Contents GET at the inventory's commit. The reader rejects a size or computed blob digest mismatch. The gate verifies both branches and keeps the compare path at one compare and three pinned Contents requests.

`GithubContents.verify_contents` validates the path, declared size, and Git blob SHA of decoded Contents bytes. Compare supplies the expected blob SHA for changed files. A cache miss checks the Contents response's own SHA at the pinned commit. If `advance_checkout` returns `ContentsIdentityMismatch`, discard the partial overlay and use a verified full checkout before publishing.

For a full archive, bind a complete Git tree for the pinned commit to the authorized repository before opening the checkout. Apply the checkout retention rules to the regular blob entries and compare that inventory with the staged files. Read those files directly and use `GitBlob.matches_git_blob` with the tree's expected SHA after checking each file's size. Reject truncated trees, missing or extra retained paths, duplicate entries, and any size or blob mismatch before publication.

The worker authorizes the installation and repository before using cached data. Its transport resolves the numeric IDs and sends bounded JSON GETs under the repository route with redirects disabled. The gate supplies that transport over loopback. The protected HTTP transport and worker integration are separate.
