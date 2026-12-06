# T4.1.3 LLM call storage foundation

**Local storage prerequisite PASS (2026-12-05 UTC). Full T4.1.3 HOLD.**
This gate covers finalized and guard-blocked call facts in PostgreSQL.
It does not authorize admission, runtime access, provider calls, or
global accounting.

## Source and contract

- Bind parent: `2793614c230163c0d1968d2daad66a01e66067b4`, tree
  `5c364e5aafaf5129b8d5c966464d4bb923b3f8cf` (live main at invocation).
- Recorded and live Mesh main: `ecae25a2b6817355a80b96096ee1de69e5310482`.
- Reconciliation receipt:
  `~/.local/state/t3-pstack/review-receipts/bind-t413-source-reconciliation.TLeI9X/`.
  Authenticated `DISPOSITION.md` SHA-256
  `7a81fc504cea7245b0e2ee40c4ddff9cdb864fcd5763bed79bf127d8d5132648`;
  `SOURCES.tsv` SHA-256
  `863395e8fd8ba7345441c31f350f948eace54e5cee97e7f167a40d5098075565`.
- Historical sources: `5383e6eba4cb8ff31c96bcae97d254c6ea21f27f` and
  `67082d2e084053cad174ed151bd542b60eaf447b`. Reused ordinary
  table/typed metadata semantics only, not reservation, controls,
  functions, grants, or retention.
- New migration: [up](../../db/migrations/postgres/20261205173806_llm_calls.up.sql)
  and [down](../../db/migrations/postgres/20261205173806_llm_calls.down.sql).
  Its UTC timestamp follows all 14 predecessor pairs.

[Section 10](../plan/10-structuring-agent.md#every-call-writes-one-llm_calls-row)
requires the owner, purpose, tier, model, provider, shapes, usage, actual
cost, timing, finish reason and outcome for every call, with zero tokens
when the guard blocks it. [Section 9](../plan/09-chat-agent.md) permits
multiple model calls, including retries and escalation, in one turn.
The ledger distinguishes these identities:

| Field | Meaning |
| --- | --- |
| `id` | Database-assigned bigint row identity. |
| `project_id, run_id, turn` | Owning run and turn, not unique per call. |
| `project_id, call_id` | Stable UUID call-fact key, supplied by the caller. A new attempted call or guard decision gets a new key; a database replay preserves the original key. |

The table accepts only the six final statuses in section 10. There are
no reservation or dispatch-state rows. The model slug describes the
requested model if no endpoint served the call; provider, HTTP status,
finish reason and usage can be absent when not observed. Guard-blocked
facts require explicit zero prompt, cached, completion and reasoning
tokens and cost, and no provider, HTTP status or finish reason.

The historical nonnegative integer counter and subset constraints remain
where the corresponding data is available. Cost is an exact, finite
nonnegative PostgreSQL `numeric` in USD with no fixed scale: unlike
integer nanodollars, this preserves provider decimal precision beyond
nine places without rounding. Unknown cost remains SQL NULL, distinct
from known zero. Unknown usage is also NULL rather than fabricated zero.
A sum of known costs alone is not evidence of total spend.

For an ordinary write/replay under established project scope, use an
explicit column insert with
`ON CONFLICT (project_id, call_id) DO NOTHING RETURNING call_id`.
On conflict, read the row by that same key in a subsequent statement
and compare all supplied facts, including nullable fields, to the
retained values. Do not treat differing facts or an absent row as an
exact replay; do not overwrite or allocate a new key for a database
retry. The fixture exercises exact replay, not a future authorized
writer API or settlement protocol.

The table and identity sequence are owner-only. Forced RLS uses the
canonical `bind.project_id` scope, without a system-read policy,
new role, runtime grant or definer function. Project-time and
project-run-turn indexes support ordinary detail and cost queries.
The project bigint FK cascades ordinary row deletion; it does not
qualify project purge, spend preservation, or deletion recovery.

## Local acceptance

[Dedicated fixture](../../db/tests/migrations/llm_calls/verify.py)
uses the existing disposable PostgreSQL harness, canonical roles
and `scripts/migrate`. It qualifies the stable 15-pair component
prefix and the actual full canonical set (the same 15 pairs at
this parent). All call facts and costs are synthetic. There was
one actual PostgreSQL 17.11 invocation, with C/C locale, UTC,
private Unix socket, no TCP, and no credentials or external endpoints.

The authenticated shared monitor executed the fixture with a 300-second
limit, 1 GiB owned scratch cap and 12 GiB free-space floor.

| Check | Observed result |
| --- | --- |
| Upgrade 14 → 15 | PASS; original migration history/checksums and seeded account/project rows retained. |
| Catalog | PASS; field types/nullability, identity, unique replay key, 18 checks, FK/cascade, indexes, forced canonical project RLS, owner-only table/sequence ACL and seven runtime-role inventories. |
| Call facts | PASS; ten facts across two projects, including six separate provider-call facts and one guard decision in a single run/turn, all six statuses, escalation and retry. |
| Exact replay | PASS; repeating each explicit key with identical facts inserts no row; all original values and row IDs retained, and distinct calls with otherwise identical metadata retained. |
| Usage and cost | PASS; all explicit values/statuses round-trip, decimal beyond nanodollar precision, exact sum of known charges, zero guard, zero actual charge and unknown cost/usage distinguished. |
| Normal scoped reads | PASS; each project's own complete facts are returned. |
| Up no-op, down, reapply | PASS; unchanged application history, schema and rows on replay; candidate down restores predecessor schema/history/rows, reapply restores empty ledger. |
| Full canonical reversal and clean application | PASS; all 15 down migrations restore empty schema, then clean 15-pair application matches upgraded schema/checksum pairs. |
| Ordinary cascade and clean replay | PASS; first project's facts disappear, second project's facts stay exact, organization and user remain; clean replay retains schema/history/remaining facts. |
| Hosted and independent review | NOT RUN. |

Fixture actual numeric exit **0** and monitor numeric exit **0**.
PostgreSQL logged readiness and completed shutdown. Monitor observed
39 owned-cluster samples, peak cluster 52,383,744 bytes, peak combined
cluster/receipt 52,666,368 bytes, minimum free space 79,132,205,056
bytes, and normal scratch removal.

Receipt:
`~/.local/state/t3-pstack/review-receipts/bind-t413-storage.rl6CSC/`.

| Evidence | SHA-256 |
| --- | --- |
| `ordinary-pg17.stdout` | `a983a2fea4796a1afee226f55f6b22b06001d993d939a27229dd5c53bdadcdd8` |
| `ordinary-pg17.result.json` | `0c9dfeb0b7474503876cede0c9148a762aa5e695c8ec824694ff65250b308db6` |
| `ordinary-pg17.monitor.jsonl` | `2b54eefa05518bde87a8e13ee1d2a8452c74764031cbbfbfa9c8963c576822d9` |
| `postgres.log` | `3a30e022b851f2c3dd17d56c4ca6ff5a7b08e240e04bf5fee3ae8aef84b4aef5` |
| `fixture-inputs.sha256` | `b441a33e2b8a5110517089ced1d9d4534945519c2bd4113bb51dbef051deb283` |

All 1,030 parent tree entries, including the 97 active law declarations,
are unchanged. No fresh law execution or preservation verdict is
claimed. The ownership check passes without a shared label.

## Remaining holds

Full T4.1.3 still needs the real guarded admission and budget path,
including no further provider requests when a project is over budget,
the background/chat breaker and common kill-switch authority
(sections 13–16), and the authorized admin cost view with reconciliation
to these facts. Reservation, ambiguous dispatch/settlement, budget
accounting of unknown or purged spend, retention and deletion-journal
policy are not established by this migration. Resolve the outstanding
authority/policy issues identified in the source reconciliation before
qualifying those paths. No provider traffic, deployment, publication,
or task checkoff occurred.

## Prospective chronological storage qualification (2026-12-06 UTC)

The preceding 14→15 observations are historical and remain unchanged.
The original author and independent ordinary storage runs passed at
`0585965903dd07592dc775a1b3fa8862c6e3104b`; neither establishes current
integration or qualification. This successor is a private recomposition
on prospective T6.2 `6d93d5b71380dfc00d3fc665f86e63e1b11f3510`, not
actual Bind main or a published PR. The normal local merge has ordered
parents original T4.1.3 / prospective T6.2. Both ledger SQL files are
byte-identical to the original independently reviewed source.

The chronological prefix now has 18 predecessor pairs and 19 total,
including alert incidents, API token metadata, GitHub deliveries and app
profiles before the original ledger timestamp. To reproduce on this
prospective source, run the dedicated fixture once on disposable
PostgreSQL 17.11 with assertions enabled, the authenticated capture and
monitor, an isolated environment, C locale, UTC, an owned private Unix
socket and the same 1 GiB scratch cap and 12 GiB free-space floor.
The fixture expects 18→19, reverses all 19 pairs, and checks that the
actual full canonical set equals that 19-pair prefix at this source.
If later pairs land, it also exercises the actual full canonical set.
No model, provider, live database, credentials or network services are
used by the fixture.

| Prospective observation | Result |
| --- | --- |
| Upgrade 18→19 | PASS; predecessor schema/history/checksum pairs and account/project rows retained. |
| Catalog and ten synthetic facts | PASS; all original ordinary catalog, round-trip, replay, exact cost and distinct-call observations retained. |
| No-op replay, candidate reversal and reapply | PASS; same retained facts and IDs; prior schema/history/rows restored by candidate down; empty ledger restored on reapply. |
| Full prefix reverse and clean reapplication | PASS; all 19 pairs reversed to empty schema, clean 19-pair schema and checksum pairs equal upgraded state. |
| Ordinary project deletion and clean replay | PASS; only first project's ordinary ledger facts removed, the other project's facts and account rows retained. |

One actual PostgreSQL 17.11 invocation, 122 named PASS assertions
and one terminal PASS marker, in original order except the three
chronology-bearing label updates. Numeric child, monitor and wrapper
exits 0/0/0. PostgreSQL readiness and completed shutdown were recorded;
the owned cluster was removed. The monitor observed 38 samples, peak
cluster 52,891,648 bytes, peak combined cluster/receipt 53,465,088 bytes
and minimum free space 118,640,324,608 bytes (sampled bounds).
All 51 input digests matched before and after the single execution.

Receipt:
`~/.local/state/t3-pstack/review-receipts/bind-t413-prospective-t62.tszLPtOA/`.

| Evidence | SHA-256 |
| --- | --- |
| `ordinary-pg17.stdout` | `899d018543a0808153decf0abae74fb09361ef6056593c09c5f35527cbf9fa89` |
| `ordinary-pg17.result.json` | `294474cec9c61cea917c0e3e3d9f99568cdff7eb93da7386bcd726358164fdbf` |
| `ordinary-pg17.monitor.jsonl` | `85cef830bae88d030ae62024bcf84bc035cb516e833fab2c335e306c68c3ac17` |
| `postgres.log` | `c579faba7ddb36dff4e1597e69f4fe510da4a4925fe5d285f3afe9684854cf01` |
| `fixture-inputs.sha256` | `0010e869cd24c33ad350c295412c16274fa947267f3a7703b9f0cd5c7325fca4` |

All 1,073 prospective-base non-task entries, 97 active law/theorem
declarations, 55 pending law files and 44 earned checkoffs are unchanged.
No law or CI execution or new acceptance or policy decision is claimed.
Fresh independent review and qualification on the actual final dependency
base, including applicable hosted checks, remain held. Full T4.1.3
remains open for guarded runtime metering, budget enforcement, breaker
and kill-switch authority, unknown and purged spend recovery, authorized
staff cost reconciliation and the named acceptance.
