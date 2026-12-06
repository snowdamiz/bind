# T3.1.4 delivery receipt storage

Disposition: **PASS — receipt storage fixture only. HOLD — complete
T3.1.4 acceptance and publication.** The original fixture exited 1; the
one authorized successor invocation exited 0 after correcting only final
disk accounting. Both migrations and all ordinary database checks are
unchanged.

## Source and scope

- Bind parent: `b632a48caf1a7c2fcb4d36862478a09a4a927b3a`, tree
  `c75f17ea79aa4748d6868076a16f33966fd3e831`.
- Recorded and checked-out Mesh: `49be1d663c551694c16b42810f01e07805ee9c65`.
  D19 #97 (upstream `cc2f`) remains pending per assignment; no pin change.
- Authenticated source preflight: `bind-t314-source-preflight-b632a48c.6HWJOrFd/AUDIT.md`,
  SHA-256 `7d029431b397384f16704d43bf1d42f2e209126fbaa07cabcb9297e9384fea30`.
  Its checked manifest SHA-256 is
  `9f1d34e23f7265991bb78f12431ab3a46fdba1462b0e00d69da106d97aa819dd`.
- Authenticated original failed receipt: `bind-t314-receipt-storage-b632a48c.TydxLcDE/AUDIT.md`,
  SHA-256 `ed0ed4ca35dae253716dfccca98f9d23c169023a6555462a86bd0074ca25480c`;
  manifest SHA-256
  `259eec3f7a385884ddff39841894a89f8545ce8af90934bc584656d601138f1a`.
  The original private worktree and its failed receipt remain unchanged.

[Plan §11, webhook handling](../plan/11-github-app.md#webhooks-are-verified-deduplicated-and-turned-into-jobs)
(lines 103–107 on the exact parent) calls for metadata, a delivery-ID
conflict no-op, and a single transaction containing the receipt and required
durable job. It rules out stored commit messages and personal information.
Only the receipt table definition from
`a2ccfb30d2302a12683aebfa52d8815ef6f90c90:db/migrations/postgres/20261127000012_github_deliveries.up.sql`
and its paired down file is reused.

The new canonical pair is
`db/migrations/postgres/20261205075547_github_deliveries.{up,down}.sql`.
The prefix was generated in UTC at 2026-12-05 07:55:47Z.
The table has exactly three fields: `delivery_id` (the primary key),
`event_name`, and `received_at`. It retains the historical C-collated text
checks and the statement timestamp default. Down drops only this table.

Deduplication is global, before any installation or project mapping in
section 11. There is no tenant key or invented tenant RLS policy. The
migration adds no grants, role or privilege changes, runtime authority,
payload, message, author, email, secret, or credential storage. Ordinary
table ACLs in the fixture belonged only to the migration owner.

## Observations from the original and successor ordinary PostgreSQL runs

The original fixture ran from 07:57:53Z to 07:57:56Z on PostgreSQL 17.11.
It used a disposable owned cluster with C locale, private Unix-domain
socket, and no TCP listener. The actual `scripts/migrate` PostgreSQL
phase ran against both databases. Only ordinary synthetic metadata was
inserted.

| Assertion | Observation |
| --- | --- |
| Baseline and upgrade | 14 existing pairs applied; upgrade to 15 preserved original history and recorded the candidate digests. |
| Clean install | All 15 pairs applied; schema and checksum history matched the upgraded database. |
| Catalog | Three exact columns, timestamp default, both historical check constraints, valid immediate unique primary index, and default owner-only ACL matched on both installs and reapply. |
| Duplicate | Same delivery returned no inserted row and preserved the first receipt and timestamp. |
| Transaction | Ordinary insert was visible within its transaction, rollback removed it, commit inserted one row, and replay changed neither row. |
| Migration replay | Schema, history, and stored receipts remained unchanged. |
| Down and reapply | Down restored the original schema and history; reapply restored the 15-pair schema with an empty receipt table. |

Shutdown was observed: `pg_ctl stop` succeeded, `pg_ctl status` returned
3 (no server running), the PID and socket were absent, and the fixture
deleted only its owned scratch directory. The retained server log confirms
shutdown. After deletion, the fixture called its bounds function with
the removed scratch path. Python raised `FileNotFoundError` at
`shutil.disk_usage`. The recorded process exit is **1**, not success.
There was no retry in that original attempt.

The largest logged scratch-and-receipt sample was 77,683,369 bytes and the
lowest logged available-space sample was 148,553,015,296 bytes. These
samples satisfy the 1 GiB cap and the 12 GiB floor; the final post-removal
bounds assertion did not execute successfully. The owned scratch was
observed absent.

The one successor run on PostgreSQL 17.11 was from 08:04:26Z to 08:04:29Z.
The fixture-only patch changes the final bounds call to count retained
receipt bytes and sample disk space on the removed scratch directory's
existing parent (`/private/tmp`), on the same filesystem. All prior bounds,
thresholds, SQL bytes, ordinary assertion code and cleanup are unchanged.
The original sources and both manifests were checked again. The ordered
assertion results were identical (60 PASS, no FAIL).

The actual successor process exit was **0**. Shutdown, absence of the PID
and socket, and absence of the owned scratch were observed. Peak sampled
scratch plus receipt was 77,781,342 bytes; minimum sampled free space was
144,203,198,464 bytes. After cleanup the retained receipt sample was
129,348 bytes and free space 144,281,743,360 bytes, within the unchanged
1 GiB cap and 12 GiB floor.

Unique local evidence:
`bind-t314-receipt-storage-rootfix-b632a48c.O5piEUjG/` (under
`~/.local/state/t3-pstack/review-receipts/`).
It retains the original exit 1 and log, the authenticated manifests,
the patched fixture and exact patch, and the successor invocation,
numeric exit, full logs and source/ownership evidence.
- Fixture patch SHA-256: `b4be3598c071a9aef56aca21fb86e6f7a8d65fea76214908a1848b2c97031dbd`.
- Successor fixture SHA-256: `a2f35e5692eead108ba153b60a345946488898d1c6edee866d2a506412797e32`.
- Successor fixture log SHA-256: `bef56a442f60d0fa672114255f4ebca6f39a0bafc75910b4b40bc3f2f5c00820`.

## Prospective chronological successor — local storage gate PASS

On the unpublished T10.5 base `ba99d0ca5248f17e0bfde3a498301c77b48f5b51`
(tree `9d6fc3695a6a13410d53f41039bd1d741a386f74`), one ordinary
PostgreSQL 17.11 invocation ran from 2026-12-06T01:09:49.367519+00:00 to 2026-12-06T01:09:54.305982+00:00.
The same canonical runner and unchanged receipt SQL applied 16 predecessor
pairs, upgraded to 17, and matched the clean 17-pair schema and checksum
history. All 53 portable fixture assertions passed, including duplicate,
rollback, commit, replay, down and reapply. The only fixture changes are
chronological counts, labels and corresponding history/schema variable
names. The earlier 14-to-15 observations above remain historical.

Child/monitor/wrapper exits: 0/0/0. The private C-locale Unix-socket
server shut down; its PID/socket and owned scratch were absent.
Monitor sampled peak combined bytes: 79,265,792; minimum sampled
free bytes: 115,186,892,800. The unchanged 1 GiB cap and 12 GiB floor
were satisfied. Evidence: `bind-t314-prospective-t105-successor.BqLXKNoP/` under
`~/.local/state/t3-pstack/review-receipts/`; raw fixture stdout SHA-256
`4c2d42933138fd61004829a003f25f0ed0d77087b3225d16afd55853541092ab`.

This is prospective local evidence, not qualification on landed Bind main
or an actual hosted PR. Publication and full T3.1.4 remain held.

## Reproduce the storage gate

The [checked-in migration fixture](../../db/tests/migrations/github_deliveries/verify.py)
uses the canonical PostgreSQL migration runner and the migration prefix
ending at `20261205075547_github_deliveries`. It checks the 16-pair baseline
and the 17-pair upgrade and clean install, independent of later migrations.
From the repository root, with PostgreSQL 17.11 installed, run:

```sh
receipt=$(mktemp -d)
if python3 -u db/tests/migrations/github_deliveries/verify.py \
  --diagnostics-dir "$receipt" > "$receipt/fixture.log" 2>&1; then
  fixture_rc=0
else
  fixture_rc=$?
fi
printf '%s\n' "$fixture_rc" > "$receipt/fixture.exit"
```

Set `PG_BINDIR` to the PostgreSQL 17.11 binary directory if `pg_config --bindir`
does not resolve to that installation. Use a fresh owner-only diagnostics
directory for each invocation. The fixture retains the server log there and
removes only its own disposable Unix-socket cluster after shutdown.
The exit must be 0; the original exit 1 and corrected exit 0 above remain
separate historical observations.

The packaging change preserves the sealed fixture's database helpers,
catalog and receipt-transaction functions, and verification body from the
canonical migration-count check through final cleanup byte for byte.
The migration prefix comes from `scripts/migrate`; the fixture still
checks the exact counts and target pair. Source-root, diagnostics and
PostgreSQL executable discovery replace receipt-local configuration.
Exact commit, tree, pin, ownership and law-source preservation are checked
outside the fixture for the candidate under review.

## Source preservation and holds

Before the fixture, Git confirmed the exact parent, tree, Mesh gitlink,
clean pinned Mesh checkout, and only the two new migration files. The
97 active law declarations were counted at that parent; existing tracked
files and law sources are unmodified. No law run was needed or performed.
The migration pair is a timestamped addition under AGENTS §5 and the
report is in a neutral path. The exact candidate ownership and diff
are checked against the immutable parent; no shared label is required.

The scoped successor gate passed. Publication remains held: qualify
and drain D19 #97 (upstream `cc2fded7`) first, then obtain fresh
independent review and applicable current/hosted qualification. There is no callback route, provider access, installation
or branch authority, job enqueue, or job queue in this candidate.
Receipt-plus-real-Jobs atomicity, the route response and admission, and
T3.1.4, T3.1.5, and T3.5.3 qualification remain separate. No push, PR,
dispatch, merge, deployment or task checkoff occurred.
