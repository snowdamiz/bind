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

## Production repo.sync

Call `Indexing.index_repo_sync(context, database_url, request, executable,
load_inputs, read_checkout, reconstruct, read_head)` from the trusted
`repo.sync` Jobs handler. Pass the original Jobs context and a
`RepoSyncIndexRequest` with the selected `RepoSyncTarget`, the checkout commit
SHA, the overall extractor version, and the work selector. Keep the target
and its authority basis from before checkout through publication. Pass the
parser executable for the requested version.

The adapter calls `read_head(target)` after reconstruction and before
opening the write transaction for `Resolve` or `Publish`. Resolve the current
head for that exact ref on GitHub and return its SHA. The adapter requires
an exact match with the checkout SHA. PostgreSQL can validate the local
repository basis, and the caller supplies the remote observation.

Use a `bind_worker` URL for the application database. The same PostgreSQL
database must host `bind-github` Jobs, initialized by `bind_migrator` with
the pinned Jobs migration. Both application migrations can run before Jobs
initialization. The adapter sets transaction-local organization and project
scope, then locks the repository authority and current Jobs attempt on the
connection that writes the data. Blob facts and parse markers use short,
separate fenced transactions. The indexer reads source, launches the parser,
reconstructs call sites, and reads the branch head outside those transactions.

Use the ordinary `Jobs.start` context with worker `repo.sync`, version 1,
and queue `github`. The adapter returns a Mesh result so the caller can
decide how to settle the job. The pin reuses an attempt number after
`snooze` and marks the job's metadata. Use failure or retry for transient
errors and preserve the runtime's metadata and scheduling fields on active
jobs. The publication fence denies snoozed jobs.

Apply the timestamped blob-cache migration through the application migration
runner. [schema.sql](schema.sql) is the standalone psql entrypoint for the
same tables. The existing `handle_index` and `handle_index_with_parsers`
entrypoints serve the legacy `index.extract` and `index.resolve` Jobs
envelopes. The production entrypoint takes the repository and attempt
authority directly from the `repo.sync` caller.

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

Run the production boundary against disposable PostgreSQL 17 with the
same toolchain. [Publication gate receipt](../../../docs/gates/repo-sync-index-publication.md)

```sh
python3 services/worker/indexing/tests/verify_publication.py
```
