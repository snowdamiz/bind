from Chat.Dispatch import ChatDispatchArtifact, ChatSourceLifetime
from Chat.Turn import ChatTurnOutput
from ChatActions import StagedAction
from ChatFrames import ChatAnswerOutcome, ChatFrameAnswer, ChatPublicEvent
from ChatToolScope import ChatToolScope
from GroundedAnswer import GroundedSentence
from Redact import scan_scalar, secrets_policy, with_vendor_prefixes
from ResultAuthority import ResultTurn, exact_uuid, lock_turn, result_error, result_thread, thread_params
from ResultWire import parse_result_number

struct ProjectionReference do
  event :: ChatPublicEvent
  expires_ns :: Int
end

fn failed_answer() -> ChatFrameAnswer do
  ChatFrameAnswer { events: [], sentences: [], outcome: FrameFailed, source_expires_ns: None }
end

fn earliest(current :: Option<Int>, deadline :: Int) -> Option<Int> do
  Some(Math.min(Option.unwrap_or(current, deadline), deadline))
end

fn source_deadline(now :: Int, sources :: List<ChatSourceLifetime>) -> Option<Int>!Unit do
  List.reduce(sources, Ok(None), fn(deadline, source) ->
    case source do
      NoTransientSource -> deadline
      CheckedSourceExpiry(ns) when ns > now -> Ok(earliest(deadline?, ns))
      _ -> Err(())
    end
  end)
end

fn turn_slot(turn :: ResultTurn, index :: Int) -> List<String> do
  let scope :: ChatToolScope = turn.scope
  thread_params(result_thread(scope)) ++ [scope.turn_id, "#{index}"]
end

fn reference_expiry(rows :: List<Map<String, String>>) -> Option<Int> do
  case rows do
    [row] -> String.to_int(Map.get(row, "expires_ns"))
    _ -> None
  end
end

fn result_reference(conn :: borrow PgConn, turn :: ResultTurn, index :: Int, id :: String,
  preview_id :: Option<String>) -> Option<ProjectionReference>!String do
  let number = Option.ok_or(parse_result_number(id), "result_invalid")?
  let preview = Option.unwrap_or(preview_id, "")
  if Option.is_some(preview_id) && !exact_uuid(preview) do return Err("result_invalid") end
  let rows = Pg.query(conn, """
    SELECT payload.expires_ns
    FROM public.chat_result_calls AS entry
    JOIN public.chat_result_payloads AS payload USING (project_id, user_id, thread_id, result_number)
    WHERE (entry.project_id, entry.user_id, entry.thread_id, entry.turn_id, entry.call_index, entry.result_number)
      = ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint, $6::integer)
      AND entry.preview_id IS NOT DISTINCT FROM nullif($7, '')::uuid
      AND entry.publication_digest IS NOT NULL
    """, turn_slot(turn, index) ++ [number, preview])?
  let event = case preview_id do
    Some(value) -> FrameItem(id, value)
    None -> FrameResult(id)
  end
  Ok(Option.map(reference_expiry(rows), fn ns -> ProjectionReference { event: event, expires_ns: ns } end))
end

fn action_kind(artifact :: ChatDispatchArtifact) -> String do
  case artifact do
    DispatchedSave(_) -> "save_item"
    DispatchedUpdate(_) -> "update_item"
    DispatchedAlert(_) -> "create_alert"
    _ -> ""
  end
end

fn action_reference(conn :: borrow PgConn, turn :: ResultTurn,
  offer :: StagedAction) -> Option<ProjectionReference>!String do
  let rows = Pg.query(conn, """
    SELECT (extract(epoch FROM expires_at) * 1000000000)::bigint AS expires_ns
    FROM public.chat_pending_actions AS action
    WHERE (project_id, user_id, thread_id, turn_id, call_index, id, kind, target_id)
      = ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint, $6::uuid, $7, $8)
      AND status = 'pending'
      AND public.dashboard_user_can_edit($1::bigint, $2::uuid)
    """, turn_slot(turn, offer.call_index) ++ [offer.action_id, offer.kind, offer.target_id])?
  Ok(Option.map(reference_expiry(rows),
    fn ns -> ProjectionReference { event: FrameAction(offer.action_id), expires_ns: ns } end))
end

fn wire_sentences(sentences :: List<GroundedSentence>) -> List<GroundedSentence>!Unit do
  if List.length(sentences) > 128 do return Err(()) end
  let text = List.map(sentences, fn sentence -> sentence.text end)
  let joined = String.join(text, "")
  if Bytes.length(Bytes.from_utf8(joined)) > 16_384 || List.any(text, fn line ->
    String.trim(line) == "" || Regex.is_match(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\p{Cf}]/, line) end) do
    return Err(())
  end
  let detectors = Result.map_err(with_vendor_prefixes(secrets_policy(), ["sk-or-v1-", "sk-proj-"]), fn _ -> () end)?
  if scan_scalar(joined, "", false, detectors) != [] do return Err(()) end
  Ok(List.map(text, fn line -> GroundedSentence { text: line, sources: [] } end))
end

fn project(conn :: borrow PgConn, turn :: ResultTurn, output :: ChatTurnOutput,
  offers :: List<StagedAction>) -> ChatFrameAnswer!String do
  lock_turn(conn, turn)?
  let artifacts = output.artifacts
  let indexes = List.map(artifacts, fn item -> item.call_index end)
  if List.length(indexes) > 10 || Set.size(Set.from_list(indexes)) != List.length(indexes)
    || List.any(indexes, fn index -> index < 0 || index > 9 end) do
    return Err("result_invalid")
  end
  if List.length(offers) > List.length(indexes) do return Err("result_invalid") end
  let offers_by_index = Map.from_list(List.map(offers, fn offer -> (offer.call_index, offer) end))
  if List.length(offers) != Map.size(offers_by_index) do return Err("result_invalid") end
  let kinds = Map.from_list(List.map(artifacts, fn item -> (item.call_index, action_kind(item.artifact)) end))
  if List.any(offers, fn offer ->
    !exact_uuid(offer.action_id) || offer.kind == "" || !Map.has_key(kinds, offer.call_index)
      || Map.get(kinds, offer.call_index) != offer.kind end) do
    return Err("result_invalid")
  end
  let sentences = case wire_sentences(output.sentences) do
    Ok(checked) -> checked
    Err(_) -> return Ok(failed_answer())
  end
  let rows = Pg.query(conn, "SELECT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint AS now_ns", [])?
  let now = case rows do
    [row] -> Option.ok_or(String.to_int(Map.get(row, "now_ns")), "result_store_unavailable")?
    _ -> return Err("result_store_unavailable")
  end
  let result_sources = for item in artifacts do
    case item.artifact do
      DispatchedQuery(_) | DispatchedPreview(_, _, _) -> item.source_lifetime
      _ -> NoTransientSource
    end
  end
  let source_limit = case source_deadline(now, output.prose_source_lifetimes ++ result_sources) do
    Ok(deadline) -> deadline
    Err(_) -> return Ok(failed_answer())
  end
  let ordered = List.sort(artifacts, fn(left, right) -> left.call_index - right.call_index end)
  let references = for item in ordered do
    let index = item.call_index
    let reference = case item.artifact do
      DispatchedQuery(id) -> result_reference(conn, turn, index, id, None)?
      DispatchedPreview(id, preview_id, _) -> result_reference(conn, turn, index, id, Some(preview_id))?
      _ ->
        if !Map.has_key(offers_by_index, index) do continue end
        action_reference(conn, turn, Map.get(offers_by_index, index))?
    end
    case reference do
      Some(value) when value.expires_ns > now -> value
      _ -> return Ok(failed_answer())
    end
  end
  let expiry = List.reduce(references, source_limit, fn(limit, reference) -> earliest(limit, reference.expires_ns) end)
  let outcome = if output.outcome == "complete" do FrameComplete else FrameFailed end
  Ok(ChatFrameAnswer { events: List.map(references, fn reference -> reference.event end),
    sentences: sentences, outcome: outcome, source_expires_ns: expiry })
end

## Project the guarded output and same-turn offers from stage_turn_actions.
## Use a current authenticated transaction and publish against this turn's claim
## before releasing the locks. Keep the resulting answer for an exact commit retry.
pub fn project_chat_turn_answer(conn :: borrow PgConn, turn :: ResultTurn,
  output :: ChatTurnOutput, offers :: List<StagedAction>) -> ChatFrameAnswer!String do
  Result.map_err(project(conn, turn, output, offers), result_error)
end
