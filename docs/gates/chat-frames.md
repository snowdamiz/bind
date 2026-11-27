# Durable chat frames

Each thread has one sequence counter. The migration preserves both sequence
numbers of every existing ask. Its stored status is `ordinal * 2 - 1` and its
stored acknowledgement is `ordinal * 2`. The migrated thread head is
`message_count * 2`. Browsers can resume from either legacy position.

The ask trigger allocates two positions in the same transaction as the question
and its admission charge. Answer publication appends an entire batch under the
same thread row lock. A racing ask can commit before or after an answer batch.
A batch contains public events in projection order, checked text frames in
sentence order, and a terminal `done`. Question ordinals still order prompt
history.

## Caller contract

Add the `bind-chat-frames` package and import `ChatFrames`. Use short
`Repo.transaction` callbacks at read committed. In each callback, authenticate
the current session, resolve project access, and set the transaction-local
`bind.user_id`, `bind.org_id`, and `bind.project_id`. Build `ChatFrameScope` from
that user and project and `ChatFrameAsk` from the returned thread ID and stored
request ID. PostgreSQL holds the membership, project access, and deletion epoch
through the frame operation. [Mesh interface](../../services/api/chat/frames/chat_frames.mpl)

| Operation | Contract |
| --- | --- |
| `prepare_chat_frame_ask(conn, scope, start_turn)` | Call before `append_chat_message` in its transaction. `true` makes the new ask eligible for a model turn. `false` allocates receipts on the same sequence without creating a turn. A retry keeps the stored eligibility. |
| `chat_frame_ask_receipt(conn, ask, reply_to)` | Call after append in the same transaction. Send the two frames after commit. `done/stored` acknowledges the question. |
| `claim_chat_frame_turn(conn, ask, attempt_id)` | Use a server-generated UUID. Only a committed `FrameClaimed(epoch)` authorizes one run. `FrameInFlight` and `FrameClosed` grant no execution permission. Start the model outside the transaction. Check that the result turn uses the claimed deletion epoch. |
| `commit_chat_frame_answer(conn, ask, attempt_id, epoch, answer)` | Pass checked `GroundedSentence` values and public events projected from the owned turn's artifacts. `FrameCommitted` carries inclusive `first_seq` and `last_seq`. An exact retry with the same attempt, projected content, outcome, and source expiry returns the same range. A different projected answer returns `FramePublicationConflict`. A missing, stale, or unowned attempt returns `FramePublicationClosed`. Return either value normally from the transaction callback so a timeout transition can commit. |
| `replay_chat_frame_page(conn, scope, thread_id, after_seq, reply_to)` | Read up to 32 frames after the last contiguous sequence. Use `chat_frame_replay_control` for the `status/replayed` control frame. Continue from `next_seq` while `next_seq < head_seq`. Use a fresh authorized replay to deliver committed answers, including after a lost acknowledgement. |

The wire encoder attaches the current command's `reply_to` to each response.
The committed sequence belongs to the thread. Accept `after_seq` through
`9_007_199_254_740_991` in the resume decoder, and let PostgreSQL check the
current head. A missing position caused by ask deletion makes the affected
page return `thread_not_found`. The cursor never skips a position.

| Public event | Durable fields |
| --- | --- |
| `FrameResult(result_id)` | `kind: "result"` and a scoped `result_id` of the form `rN` |
| `FrameItem(result_id, preview_id)` | `kind: "item"`, `result_id`, and the preview UUID as `item_id` |
| `FrameAction(action_id)` | `kind: "action"` and the pending-action UUID as `action_id` |

The caller projects result and action references from its own checked
artifacts and resolves them through the existing scoped stores. Use
`FrameComplete`, `FrameFailed`, or `FrameCancelled` for the terminal outcome.
The browser needs to distinguish `done/stored` from the terminal answer frame
and advance its cursor on `status/expired`. The terminal frame can include the
fixed code `turn_timeout`, `authority_changed`, or `source_expired`.

## Lifetime and recovery

The store accepts up to 20 reference events and 128 checked sentences per
answer. The combined sentence text is limited to 16 KiB of UTF-8. The package
checks for credential patterns, including the Bind scrubber's token catalog
and the OpenRouter and OpenAI project prefixes. Only the rendered checked text
and public reference IDs enter frame payloads. Keep raw tool output, hidden
drafts, arguments, credentials, and unchecked text outside the projection.

Answer text and references have a conservative lifetime of up to 24 hours from
publication. Pass the earliest source deadline in `source_expires_ns` when
any transient data informed the answer or supplies an event, even when the
answer quotes only a substituted value. Use `None` for a projection without
transient inputs. If a transient input has an unknown lifetime, publish a
terminal outcome without that content. The result and pending-action stores
govern independent access to their payloads.

Replay replaces expired or older-deletion-epoch content with
`status/expired` at the same sequences. It returns no frames when deletion
authority is pending, tombstoned, or unavailable. A new epoch conservatively
invalidates every older answer payload in that project. Keep the deletion
journal current on restore. The worker can call
`SELECT public.chat_frames_purge(1000)` in batches to clear hidden payloads.
Ask, thread, user, and project deletion cascade to their frames and receipts.
The retention worker schedule and the deletion job's selection of chat
messages belong to the caller integration.

An upgraded ask can be claimed once during its first 120 seconds. The first
claim, publication attempt, or replay that observes an expired turn closes it.
A replay can also close a claim whose deletion epoch changed. A lost claim
acknowledgement leaves the turn in flight until that deadline. Retrying an
expired turn requires a fresh ask request ID. A lost publication
acknowledgement uses the exact original publication input and attempt ID.

## Cutover

Apply the migration before activating the new route. Legacy writers remain
compatible while each thread has only its question receipt pairs. Deploy the
browser decoder for the new frame kinds and drain legacy WebSocket readers and
writers before enabling new turns. An old writer encounters a database error
if its computed sequence would differ from the allocated sequence. The down
migration refuses to discard upgraded turn state or an independent thread
head. The updated WebSocket reader can replay those threads and accept new
receipt-only questions when turn execution is disabled.

## Verification

The native fixture passed on macOS arm64 with Mesh 0.1.8 and PostgreSQL
17.11. It builds the existing ask store, session authentication, and the new
frame module in a temporary directory. It applies the migration as a
non-superuser without `BYPASSRLS`. [Native gate](../../services/api/chat/frames/fixture/verify.py)

- Up, down, and up preserve legacy odd and even resume cursors. The legacy
  writer stays compatible before answer allocation and fails closed afterward.
- Competing asks and answers receive contiguous, nonoverlapping sequences.
  Replay returns the exact reference, checked text, and terminal frame order.
- A reconnect across the 32-frame page boundary returns every sequence once.
  Timeout and expiry retain usable cursors. Oversized text, a provider
  credential, and an invalid reference shape change no positions.
- The fixture drops a PostgreSQL `COMMIT` acknowledgement after the answer
  commits. An exact retry returns the original range with one durable effect.
- Foreign users, foreign projects, invalid sessions, and project deletion
  receive no owned content. Record deletion masks an older answer, closes a
  stale publication, and allows the worker to clear the hidden payloads.
  Removing an ask cascades to its frames.

```sh
MESHC=/path/to/pinned/meshc \
  MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/chat/frames/fixture/verify.py
```

The WebSocket gate also replays a stored answer over the native listener and
accepts a later ask on the same sequence with turn execution disabled. The
assembled browser gate replays a stored action frame and confirms the proposed
dashboard save. Live model execution is outside these checks.
[WebSocket gate](../../services/api/chat/README.md#native-proof) ·
[Browser confirmation gate](chat-confirmation-wire.md#assembled-browser-verification)
