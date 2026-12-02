# Pending structural theorem obligations (D20 / M17)

The scalar laws in `../laws/transitions.law` are active, not pending. The current-contract receipt records 16 verified active scalar laws. The collection and trace obligations below have not been encoded or classified as unsupported. The following are
the remaining **theorem specifications**, not executed `.law` files,
not proved predicates on precomputed booleans, and not claims that the
checker refused them. Track their encoding and checker qualification
under [Bind M17 #41](https://github.com/snowdamiz/bind/issues/41).
Keep the existing schedule regressions. Encode the collection transitions
against the actual loader model (including state/history), then try
the pinned checker. Only a genuinely reported unsupported new law belongs
outside the active root; record the reason and source location then move
it in once supported. Checker crashes, falsifications, regressions and
disagreements are upstream defects, not grounds for hiding active laws.

Let a trace be a finite sequence of the legal actions of `Model` in
`../../model.py`, starting at its empty state. Let `J` be the journal,
`F` the finished units with their pinned source inputs, `P` the
published generation replacement membership and `T` the log TTL floor.
The outstanding proof domains are lists/multisets, maps and sets with
structured identity keys, temporal/inductive invariants and a projection
of the externally atomic storage steps. Use the simulator's Python
oracle as the independent specification for expected outcomes.

| Invariant | Remaining theorem to encode over transitions (base + step / drain where noted) | Regression witnesses |
| --- | --- | --- |
| I1 acknowledged logs | From a landed input, ordinals and original indexes yield pairwise distinct identities (including the unsigned 40/24-bit range and overflow policy). First-copy ownership remains stable through expiry/replay. A claimed unit's pinned policy and exact part manifest are stable; valid admission, settlement, mark, finish and restore transitions preserve multiplicity ≤ 1. At drain, the visible log multiset equals first-copy valid records of accepted/landed inputs minus journal matches and timestamps below T, with explicit dispositions for all omitted records. | duplicate copies, owner expiry, stale writer, 20 partitions, partial membership, pinned retention, poison, restoration |
| I2 events | Snapshot pins are nondecreasing for successive new claims per shard (including implicit claims without a refresh); the refresh floor includes the latest available and claimed versions, and no unpublished version can be fetched. At generation open, pin the set E of eligible **committed** visible source identities below the frontier; advances of T do not alter E. Every hidden retry replaces its chunk rather than appending. A completion mark is admitted only after the chunk's writes settle and its stored multiset equals the full pinned expected rows for that day minus current J matches (no extras, omissions, duplicates or wrong partition/payload). Preserve the exact journal-adjusted expected rows at each verified mark on the current target. Since physical purge is fenced while a generation is pending, a later deletion can hide but not remove a verified row before publication; reset this evidence with the pending marks on restore. On publish, require all verified marks and equality of the full physical generation's day-keyed row multiset to those expectations, including unexpected chunks and journal-hidden rows (no extra, missing, misplaced, changed or duplicated rows anywhere). Update P only on E, preserve all other identities, and expose exactly the selected row per logical record/rec_seq with the correct original payload and parser version. A subsequent correction changes only its own E; rebuilding published generations during restore preserves P and deletes J matches. | implicit snapshot downgrade, expiry before and during generation, exact generation mark and corrupted hidden retry, unexpected day and post-mark corruption at cutover (including deleted copies), late device, strict/edge exclusion, successive generation in profile 8, restore |
| I3 billing | The ledger equals a fold over *first eligible successful finish* actions by segment and project, summing accepted first-copy valid input bytes not hidden at that finish. Inductively, a replayed finish or skipped copy adds zero, and deletion/TTL/backfill/restore cannot mutate already recorded charges. | duplicate same/cross segment, delete during write, rebill-on-restore |
| I4 watermark | For each shard and every trace prefix, the watermark is nondecreasing and does not exceed the flush of any unsettled input or PUT that can still land. Include per-stream prefix/terminal-slot closure, global ordinal allocation, stream registration, restore floor, and min over the actual open-stream set. `watermark_after`'s scalar law cannot establish that its supplied bound is authoritative. | idle stream with late PUT, multiple streams/shards, old replay |
| I5 rollups | For every independently mature key, a clean rollup is the same multiset aggregation (counts, bytes, actor set) as the selected base rows. Every admitted write first commits dirty intent for its affected keys; these keys stay dirty until all writes affecting them settle. No packet may clear a dirty key on stale revision or while an affected write is unresolved. Every mutation including logical TTL of visible unfinished rows, deletion, late rows, cutover and restore invalidates all affected buckets; once drain terminates, all mature keys are clean and equal the aggregation, including empty keys. | stale packet, mature write admission and unsettled-write install fence, unfinished-row expiry, 1000-row reparse, independent maturity |
| I6 deletion | Journal grows monotonically. For every trace prefix after a journal commit, no matching identity appears on any readable target; neither a late write nor hidden generation publish nor restore can remove that restriction. Readability is false until replay and published generation rebuild complete. | in-flight delete, hidden retry, restore with deletion/cutover, open-restore control |

Two cross-invariant obligations also remain structural:

- Metadata rollback (I1–I6): the trusted committed history survives independently of a rolled-back image. Reopening requires exact recovered identities, policy pins, owners, manifests, settlement and visibility state through the externally effective boundary. The physical effects of admitted work survive rollback. No authoritative operation or read is permitted before complete evidence and terminal drain. The independent oracle checks the older image and the recovered state against its retained action journal.
- Privacy (I1/I2/I5/I6): a new restriction hides unverified affected records, derivatives and caches even if previously admitted work lands late. It cannot silently change pinned inputs, select new frozen membership, or allow old-policy replay or publication. Unknown source origin cannot enter a normal correction. The model withholds the affected project and supplies no qualified historical remedy.

The scalar laws cover admissibility/selection decisions *given their
inputs*. The obligations here require proving the inputs actually
represent the surrounding state (e.g. complete marks mean exact part
membership; the entire physical generation still matches verified mark-time
expectations at publication), not assuming those global facts as theorem
conclusions. Real storage/admission/drain/replica visibility, clock and
backup guarantees remain integration assumptions, outside pure proofs.
