from GroundedAnswer import GroundedSentence
from Redact import scan_scalar, secrets_policy, with_vendor_prefixes

## Use the user and project from the current authenticated transaction.
pub struct ChatFrameScope do
  project_id :: Int
  user_id :: String
end

pub struct ChatFrameAsk do
  scope :: ChatFrameScope
  thread_id :: String
  request_id :: String
end

pub type ChatFrameClaim do
  FrameClaimed(Int)
  FrameInFlight
  FrameClosed
end

pub type ChatPublicEvent do
  FrameResult(String)
  FrameItem(String, String)
  FrameAction(String)
end

pub type ChatAnswerOutcome do
  FrameComplete
  FrameFailed
  FrameCancelled
end

pub struct ChatFrameAnswer do
  events :: List<ChatPublicEvent>
  sentences :: List<GroundedSentence>
  outcome :: ChatAnswerOutcome
  source_expires_ns :: Option<Int>
end

pub struct ChatFrameReceipt do
  first_seq :: Int
  last_seq :: Int
end deriving(Row)

pub type ChatFramePublication do
  FrameCommitted(ChatFrameReceipt)
  FramePublicationClosed
  FramePublicationConflict
end

pub struct ChatFramePage do
  head_seq :: Int
  next_seq :: Int
  frames :: List<String>
end

fn scope_arguments(scope :: ChatFrameScope) -> List<String> do
  ["#{scope.project_id}", scope.user_id]
end

fn ask_arguments(ask :: ChatFrameAsk) -> List<String> do
  scope_arguments(ask.scope) ++ [ask.thread_id, ask.request_id]
end

fn frame_query(conn :: borrow PgConn, sql :: String,
  arguments :: List<String>) -> List<Map<String, String>>!String do
  Result.map_err(Pg.query(conn, sql, arguments), fn _ -> "storage_unavailable" end)
end

## Call before append_chat_message in the same authorized ask transaction.
pub fn prepare_chat_frame_ask(conn :: borrow PgConn, scope :: ChatFrameScope, start_turn :: Bool) -> Unit!String do
  let rows = frame_query(conn, """
    SELECT public.chat_frames_prepare_ask($1::bigint, $2::uuid, $3::boolean) AS allowed
    """, scope_arguments(scope) ++ [Json.encode_bool(start_turn)])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> Ok(())
    [_] -> Err("access_revoked")
    _ -> Err("storage_unavailable")
  end
end

## Reply only after the app's transaction commits. The stored ask retry has
## the same two positions even when an answer has already been published.
pub fn chat_frame_ask_receipt(conn :: borrow PgConn, ask :: ChatFrameAsk,
  reply_to :: Int) -> List<String>!String do
  let rows = frame_query(conn, """
    SELECT body FROM public.chat_frames_ask_receipt($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::bigint)
    """, ask_arguments(ask) ++ ["#{reply_to}"])?
  case rows do
    [status, done] -> Ok([Map.get(status, "body"), Map.get(done, "body")])
    _ -> Err("thread_not_found")
  end
end

## Only a committed FrameClaimed grants permission to start the model turn.
pub fn claim_chat_frame_turn(conn :: borrow PgConn, ask :: ChatFrameAsk,
  attempt_id :: String) -> ChatFrameClaim!String do
  let rows = frame_query(conn, """
    SELECT status, deletion_epoch FROM public.chat_frames_claim($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::uuid)
    """, ask_arguments(ask) ++ [attempt_id])?
  case rows do
    [row] ->
      case Map.get(row, "status") do
        "claimed" ->
          let epoch = Option.ok_or(String.to_int(Map.get(row, "deletion_epoch")), "storage_unavailable")?
          Ok(FrameClaimed(epoch))
        "in_flight" -> Ok(FrameInFlight)
        "closed" -> Ok(FrameClosed)
        "access_revoked" -> Err("access_revoked")
        _ -> Err("storage_unavailable")
      end
    _ -> Err("storage_unavailable")
  end
end

fn event_payload(event :: ChatPublicEvent) -> Json do
  case event do
    FrameResult(result_id) -> json { kind: "result", result_id: result_id }
    FrameItem(result_id, preview_id) -> json { kind: "item", result_id: result_id, item_id: preview_id }
    FrameAction(action_id) -> json { kind: "action", action_id: action_id }
  end
end

fn content_payload(answer :: ChatFrameAnswer) -> String!String do
  if List.length(answer.events) > 20 || List.length(answer.sentences) > 128 do
    return Err("frame_invalid")
  end
  let sentences = List.map(answer.sentences, fn sentence -> sentence.text end)
  let total = List.reduce(sentences, 0, fn bytes, value -> bytes + Bytes.length(Bytes.from_utf8(value)) end)
  if total > 16_384 || List.any(sentences, fn value -> String.trim(value) == ""
    || Regex.is_match(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\p{Cf}]/, value) end) do
    return Err("frame_invalid")
  end
  let prose = String.join(sentences, "")
  let detectors = Result.map_err(with_vendor_prefixes(secrets_policy(), ["sk-or-v1-", "sk-proj-"]),
    fn _ -> "frame_invalid" end)?
  if scan_scalar(prose, "", false, detectors) != [] do
    return Err("frame_invalid")
  end
  let events = List.map(answer.events, event_payload)
  let texts = List.map(sentences, fn text -> json { kind: "text", text: text } end)
  Ok("[" <> String.join(List.map(events ++ texts, fn entry -> Json.encode(entry) end), ",") <> "]")
end

fn outcome_name(outcome :: ChatAnswerOutcome) -> String do
  case outcome do
    FrameComplete -> "complete"
    FrameFailed -> "failed"
    FrameCancelled -> "cancelled"
  end
end

## Use checked sentences and references projected from the turn's durable
## artifacts. source_expires_ns is the earliest expiry of any transient input.
pub fn commit_chat_frame_answer(conn :: borrow PgConn, ask :: ChatFrameAsk,
  attempt_id :: String, deletion_epoch :: Int, answer :: ChatFrameAnswer) -> ChatFramePublication!String do
  let content = content_payload(answer)?
  let expiry = case answer.source_expires_ns do
    Some(ns) -> "#{ns}"
    None -> ""
  end
  let rows = frame_query(conn, """
    SELECT status, first_seq, last_seq FROM public.chat_frames_publish(
      $1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::uuid, $6::bigint, $7, $8::jsonb, nullif($9, '')::bigint
    )
    """, ask_arguments(ask) ++ [attempt_id, "#{deletion_epoch}", outcome_name(answer.outcome), content, expiry])?
  case rows do
    [row] ->
      case Map.get(row, "status") do
        "committed" ->
          let receipt = ChatFrameReceipt.from_row(row)?
          Ok(FrameCommitted(receipt))
        "closed" -> Ok(FramePublicationClosed)
        "frame_conflict" -> Ok(FramePublicationConflict)
        "access_revoked" | "frame_invalid" -> Err(Map.get(row, "status"))
        _ -> Err("storage_unavailable")
      end
    _ -> Err("storage_unavailable")
  end
end

pub fn replay_chat_frame_page(conn :: borrow PgConn, scope :: ChatFrameScope, thread_id :: String,
  after_seq :: Int, reply_to :: Int) -> ChatFramePage!String do
  let rows = frame_query(conn, """
    SELECT status, head_seq, seq, body FROM public.chat_frames_replay(
      $1::bigint, $2::uuid, $3::uuid, $4::bigint, $5::bigint
    )
    """, scope_arguments(scope) ++ [thread_id, "#{after_seq}", "#{reply_to}"])?
  case rows do
    [] -> Err("storage_unavailable")
    row :: _ ->
      case Map.get(row, "status") do
        "ok" ->
          let head = Option.ok_or(String.to_int(Map.get(row, "head_seq")), "storage_unavailable")?
          let frames = if Map.get(row, "seq") == "" do [] else
            List.map(rows, fn entry -> Map.get(entry, "body") end)
          end
          Ok(ChatFramePage { head_seq: head, next_seq: after_seq + List.length(frames), frames: frames })
        "thread_not_found" | "invalid_cursor" | "access_revoked" -> Err(Map.get(row, "status"))
        _ -> Err("storage_unavailable")
      end
  end
end

pub fn chat_frame_replay_control(page :: ChatFramePage, thread_id :: String, reply_to :: Int) -> String do
  Json.encode(json {
    kind: "status", status: "replayed", seq: 0, reply_to: reply_to, thread_id: thread_id,
    next_seq: page.next_seq, head_seq: page.head_seq, has_more: page.next_seq < page.head_seq
  })
end
