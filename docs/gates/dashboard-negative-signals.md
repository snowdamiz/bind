# Dashboard negative signals

Manual saves record a permanent candidate suppression when the committed revision removes a bound agent item and the server changelog records its `retire_item`. The binding comes from trusted publication metadata carried forward from the preceding revision. Two deletions of one archetype within a rolling 90-day window suppress that archetype for 90 days from the second deletion. A later deletion paired with another within the window extends the deadline. Two distinct items deleted in one save count separately.

An audited revert suppresses the candidate keys and exact target ID and title pairs from the reverted revision's applied metadata. Reverts and agent retirements leave the archetype deletion count alone. Dismissals retain their existing 90-day expiry and share the candidate store with permanent suppressions.

## Publisher contract

In the existing fenced automatic publication transaction, use `dashboard_publish_agent_revision(project, expected_head, run_id, lease, snapshot, summary, changes, suggested, applied)` for the revision CAS. The worker stages suggestions before the CAS and finishes the run with the returned revision in the same transaction. The CAS derives the agent actor and trigger from the run, checks the publication lease and policy, and stores the companion with the immutable revision. [Run publication contract](dashboard-runs.md)

The `applied` parameter is a JSON array with at most 256 entries and a 64 KiB serialized limit. Its closed objects have these shapes.

| Operation | Fields | Source |
| --- | --- | --- |
| `add_item` | `op`, `item`, `candidate_key`, `archetype` | Resolved item ID, `key_string` of the applied candidate key, and that candidate's catalog archetype. The item is new in the published snapshot. |
| `replace_item` | `op`, `item`, `candidate_key`, `archetype` | Resolved item ID and the replacement candidate's key and archetype. The item already exists and the published query differs. |
| `rename` | `op`, `target_kind`, `target_id`, `title` | The `item`, `page`, or `section` kind, resolved ID, and exact final published title. The target exists in both revisions and its title changes. |

Build the companion from applied operations after assembly and validation. For `add_item` and `replace_item`, the assembler's applied candidate and the admitted candidate's archetype supply the identity. For title changes, use the validated snapshot's final title, including any fallback, and collapse repeated edits to one transition per target. A replacement that changes a title contributes both entries. A new container's initial title, description-only changes, candidate-free notes, and suggestions contribute no rows. Pass an empty array when the revision has no eligible changes. PostgreSQL rejects malformed and duplicate metadata and checks targets against the two snapshots under the CAS.

At the load stage, use `read_dashboard_negative_signals` on the scoped transaction. Pass `suppressions` to `RankingInput` and `suppressed_renames` to `PatchEvidence`. Refresh the inputs after obtaining the publication locks when scoring or patch assembly used an earlier read. The existing suggestion staging authority also checks active candidate suppressions. [Mesh reader](../../services/worker/dashboard/negative_signals/dashboard_negative_signals.mpl)

Suggestion acceptance stores the companion in the same transaction as the revision. The acceptance migration matches the changelog to the trusted stored operations and checks candidate bindings and rename titles against the published snapshots. The browser gate verifies the rename companion for an accepted suggestion. Automatic publisher wiring and the settings action for lifting a permanent suppression remain open. [Suggestion acceptance gate](dashboard-suggestions.md)

## Verification

Run the gate with a compiler and runtime built at the Bind Mesh pin.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 services/worker/dashboard/negative_signals/tests/verify.py
```

The gate uses Bind's pinned PostgreSQL image, the runtime API and worker roles, and the real Mesh ranking and patch assembly functions. It exercises the head CAS, transaction rollback, audited reverts, dismissal reuse, the deletion window, project isolation, and migration rollback and reapply. The gate removes its PostgreSQL container and temporary Mesh build.

The gate passed on PostgreSQL 18.7 with Mesh at the Bind pin `61f423a8`. The existing suggestion and revert gates also passed on PostgreSQL 17.11 with the same Mesh build.
