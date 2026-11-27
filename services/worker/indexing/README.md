# Commit indexing

`Indexing.enqueue_index` enqueues a commit and work selector in Mesh Jobs. A
named handler in the worker executable calls `Indexing.handle_index`.
`runner_config` registers `index.extract` and `index.resolve` in the
`indexing` queue with fresh-process execution. Each attempt has a 60-second
timeout.

- `Extract(chunk)` caches native `FileFacts` for a caller-defined chunk.
- `Resolve(chunk)` uses cached facts and the caller's reconstruction to
  write immutable file indexes. The caller can reuse those IDs at publication.
- `Publish` resolves any remaining files and publishes one immutable
  manifest. The call-site rows for those files and the manifest commit in
  the same transaction. A small commit can start with `Publish`.

Each chunk accepts up to 200 files and 20 MiB of eligible source. The
indexer skips files over 512 KiB and files in the plan's ignored directories.
The native extractor applies the 2,000-character line limit. The launcher
starts the parser with an empty environment, passes only the language and
source bytes, and kills and reaps it at the two-second deadline.

A marker commits before each parse. The next attempt for the same commit
skips a blob whose marker has no result. A second unresolved marker, from
another commit, records poison on recovery. The cache is scoped to the
linked project and repository. Within that scope, the key includes the Git
blob SHA, overall indexer version, and grammar tag.

## Indexer versions

`CommitKey.extractor_version` is the overall indexer version stored with
the manifest, file indexes, cache entries, and parse markers. The parser's
`FileFacts.extractor_version` identifies the raw schema for one language.

| Indexer version | TypeScript, TSX, JavaScript, JSX | Swift |
| --- | --- | --- |
| 1 | FileFacts v1 | FileFacts v1 |
| 2 | FileFacts v1 | FileFacts v2 |

The worker checks the raw schema and language on cache hits and after a
parse. Each overall version keeps its own cache entries and file-index
references. Mesh Jobs also uses the overall version to route attempts
to runners that advertise that version. To serve both versions, pass the
two parser executable paths to `handle_index_with_parsers`, keyed by
overall version. Retain the pre-Swift-v2 parser for v1 cache misses.

## Caller contract

The checkout provider supplies a stable, commit-pinned inventory and
verifies each file against its Git blob SHA before returning its bytes.
It supplies only regular files under the checkout. It handles refetch
when a worker misses the local cache. Keep the chunk selector stable across
retries and use a stable enqueue request key.

The caller sequences extraction, sink discovery, resolution, and publication
for larger commits. The reconstruction callback supplies call-site arrays
in input order, with each file's path and a hex resolve hash that covers
the extractor version, sink set, and imported constants. At publication,
the caller supplies the complete retained file-index ID list for unchanged
or staged files. PostgreSQL checks that each referenced index belongs to
the project, repository, and extractor version, with one index per path.
The caller establishes membership in the requested Git commit.

The deployment owns worker registration, parser artifact placement, Jobs
role grants, and promotion of [schema.sql](schema.sql) into the migration
sequence after the call-site schema. The fixture runs application SQL
as `bind_worker` and Jobs as the disposable database owner. Ordinary
`Jobs.start` fences settlement. Publication uses a separate application
transaction. A production fence for cancellation, lease loss, or a
repository unlink followed by relink needs an authority that reaches that
transaction.

## Verification

Run the fixture from the worktree with `MESHC` set to the pinned compiler,
Rust 1.99.0 on the rustup toolchain, and PostgreSQL binaries available
through `pg_config` or `PG_BINDIR`.

```sh
python3 services/worker/indexing/tests/verify.py
```

The fixture runs the real parser and Jobs runner on disposable PostgreSQL.
It injects SIGSEGV and a hung parser, checks that failed attempts publish
no snapshot, and verifies retry, poison, reused indexes, staged chunks,
and rollback if PostgreSQL rejects publication.

To run the mixed TypeScript and Swift fixture, pass a parser built with
`build.sh` from the original v1 indexing source.

```sh
python3 services/worker/indexing/tests/verify.py --legacy-parser /path/to/parser-v1
```

The fixture publishes the same checkout at both overall versions. It checks
the reconstructed skeletons, retains the original v1 cache and manifest, and
rejects an incompatible cache entry.
