from Chat.Dispatch import ChatDispatchConfig, start_chat_turn_budget
from Chat.Turn import ChatTurnConfig, ChatTurnOptions, ChatTurnOutput, run_chat_turn
from Chat.TurnActions import stage_turn_actions
from Chat.TurnProjection import project_chat_turn_answer
from ChatActions import StagedAction
from ChatFrames import (
  ChatAnswerOutcome, ChatFrameAnswer, ChatFrameAsk, ChatFrameClaim, ChatFramePublication,
  ChatFrameReceipt, ChatFrameScope, claim_chat_frame_turn, commit_chat_frame_answer
)
from ChatReadBudget import ChatReadBudget
from ChatResultStore import open_result_turn
from ResultAuthority import ResultThread, ResultTurn, exact_uuid, lock_member, lock_turn, thread_params
from Session import authenticate_session

pub type ChatTurnExecution do
  TurnPublished(ChatFrameReceipt)
  TurnFailed(ChatFrameReceipt, String)
  TurnInFlight
  TurnClosed
end

struct ExecutionClaim do
  ask :: ChatFrameAsk
  attempt_id :: String
  deletion_epoch :: Int
  deadline_ns :: Int
end

type ClaimDecision do
  Claimed(ExecutionClaim)
  InFlight
  Closed
end

type PublicationInput do
  CheckedTurn(ResultTurn, ChatTurnOutput, List<StagedAction>)
  FailedTurn(String)
end

struct PreparedAnswer do
  answer :: ChatFrameAnswer
  failure :: String
end

type PublicationAttempt do
  Acknowledged(ChatTurnExecution)
  Unacknowledged(PreparedAnswer)
end

fn execution_error(reason :: String) -> String do
  if reason == "access_revoked" do reason else "storage_unavailable" end
end

fn authenticate_thread_user(conn :: borrow PgConn, session_token :: String, thread :: ResultThread) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let session = Option.ok_or(authenticate_session(conn, session_token)?, "access_revoked")?
  if session.user_id != thread.user_id do return Err("access_revoked") end
  Ok(())
end

fn authorize(conn :: borrow PgConn, session_token :: String, thread :: ResultThread) -> Unit!String do
  authenticate_thread_user(conn, session_token, thread)?
  case lock_member(conn, thread) do
    Err("result_scope_denied") -> Err("access_revoked")
    result -> result
  end
end

fn claim_turn(pool :: PoolHandle, token :: String, thread :: ResultThread, request_id :: String,
  deadline_ns :: Int) -> ClaimDecision!String do
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    authorize(conn, token, thread)?
    let ask = ChatFrameAsk { scope: ChatFrameScope { project_id: thread.project_id, user_id: thread.user_id },
      thread_id: thread.thread_id, request_id: request_id }
    let ids = Pg.query(conn, "SELECT gen_random_uuid()::text AS attempt", [])?
    let attempt = case ids do
      [row] -> Map.get(row, "attempt")
      _ -> return Err("storage_unavailable")
    end
    let decision = claim_chat_frame_turn(conn, ask, attempt)?
    case decision do
      FrameInFlight -> Ok(InFlight)
      FrameClosed -> Ok(Closed)
      FrameClaimed(epoch) ->
        # Ask creation precedes the frame-store trigger in the same transaction.
        # Use its timestamp as a conservative bound on the stored claim lifetime.
        let observed_ns = Monotonic.now_nanos()
        let rows = Pg.query(conn, """
          SELECT floor(extract(epoch FROM (created_at + interval '120 seconds' - clock_timestamp()))
            * 1000000000)::bigint AS remaining_ns
          FROM public.chat_messages
          WHERE (project_id, user_id, thread_id, request_id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid)
          """, thread_params(thread) ++ [request_id])?
        let remaining = case rows do
          [row] -> Option.ok_or(String.to_int(Map.get(row, "remaining_ns")), "storage_unavailable")?
          _ -> return Err("storage_unavailable")
        end
        Ok(Claimed(ExecutionClaim { ask: ask, attempt_id: attempt, deletion_epoch: epoch,
          deadline_ns: Math.min(deadline_ns, observed_ns + Math.max(0, Math.min(remaining, 120_000_000_000))) }))
    end
  end)
  # Only an acknowledged claim commit may start provider execution.
  Result.map_err(result, execution_error)
end

fn fixed_failure(reason :: String) -> PreparedAnswer do
  PreparedAnswer { answer: ChatFrameAnswer { events: [], sentences: [], outcome: FrameFailed,
    source_expires_ns: None }, failure: reason }
end

fn prepare_answer(conn :: borrow PgConn, claim :: ExecutionClaim,
  input :: PublicationInput) -> PreparedAnswer!String do
  if Monotonic.now_nanos() >= claim.deadline_ns do
    return Ok(fixed_failure("turn_timeout"))
  end
  case input do
    FailedTurn(reason) -> Ok(fixed_failure(reason))
    CheckedTurn(turn, output, offers) ->
      case project_chat_turn_answer(conn, turn, output, offers) do
        Ok(answer) ->
          if Monotonic.now_nanos() >= claim.deadline_ns do
            return Ok(fixed_failure("turn_timeout"))
          end
          Ok(PreparedAnswer { answer: answer, failure: "turn_failed" })
        Err("result_scope_denied") | Err("result_authority_changed") | Err("result_invalid") ->
          Ok(fixed_failure("turn_result_unavailable"))
        Err(reason) -> Err(reason)
      end
  end
end

fn commit_answer(conn :: borrow PgConn, claim :: ExecutionClaim,
  prepared :: PreparedAnswer) -> ChatTurnExecution!String do
  case commit_chat_frame_answer(conn, claim.ask, claim.attempt_id, claim.deletion_epoch, prepared.answer)? do
    FrameCommitted(receipt) ->
      case prepared.answer.outcome do
        FrameComplete -> Ok(TurnPublished(receipt))
        _ -> Ok(TurnFailed(receipt, prepared.failure))
      end
    FramePublicationClosed -> Ok(TurnClosed)
    FramePublicationConflict -> Err("storage_unavailable")
  end
end

fn write_answer(conn :: borrow PgConn, token :: String, thread :: ResultThread,
  claim :: ExecutionClaim, input :: PublicationInput) -> (PreparedAnswer, ChatTurnExecution)!String do
  authorize(conn, token, thread)?
  let prepared = prepare_answer(conn, claim, input)?
  let outcome = commit_answer(conn, claim, prepared)?
  Ok((prepared, outcome))
end

fn publish_once(conn :: borrow PgConn, token :: String, thread :: ResultThread,
  claim :: ExecutionClaim, input :: PublicationInput) -> PublicationAttempt!String do
  Pg.begin(conn)?
  let (prepared, outcome) = write_answer(conn, token, thread, claim, input)?
  # Keep the projected value and the commit acknowledgement as separate results.
  case Pg.commit(conn) do
    Ok(_) -> Ok(Acknowledged(outcome))
    Err(_) -> Ok(Unacknowledged(prepared))
  end
end

fn publish(pool :: PoolHandle, database_url :: String, token :: String, thread :: ResultThread,
  claim :: ExecutionClaim, input :: PublicationInput) -> ChatTurnExecution!String do
  let publication_conn = case Pg.connect(database_url) do
    Ok(conn) -> conn
    Err(_) -> return Err("storage_unavailable")
  end
  let result = publish_once(publication_conn, token, thread, claim, input)
  # Closing this dedicated connection also rolls back any open transaction.
  Pg.close(publication_conn)
  case Result.map_err(result, execution_error)? do
    Acknowledged(outcome) -> Ok(outcome)
    Unacknowledged(prepared) ->
      Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) do
        authorize(conn, token, thread)?
        commit_answer(conn, claim, prepared)
      end), execution_error)
  end
end

fn verify_turn(pool :: PoolHandle, token :: String, thread :: ResultThread, turn :: ResultTurn) -> Unit!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    authenticate_thread_user(conn, token, thread)?
    lock_turn(conn, turn)
  end)
end

fn run_claim(pool :: PoolHandle, token :: String, thread :: ResultThread, claim :: ExecutionClaim,
  configure :: Fun(ResultTurn) -> ChatTurnConfig!String, options :: ChatTurnOptions) -> PublicationInput!String do
  if Monotonic.now_nanos() >= claim.deadline_ns do return Ok(FailedTurn("turn_timeout")) end
  let turn = case open_result_turn(pool, thread, claim.ask.request_id) do
    Ok(turn) when turn.basis.deletion_epoch == claim.deletion_epoch -> turn
    _ -> return Ok(FailedTurn("turn_result_unavailable"))
  end
  let config = case configure(turn) do
    Ok(config) ->
      let dispatch :: ChatDispatchConfig = config.dispatch
      %{config | dispatch: %{dispatch | pool: pool}}
    Err(_) -> return Ok(FailedTurn("turn_config_unavailable"))
  end
  case verify_turn(pool, token, thread, turn) do
    Ok(_) -> ()
    Err("access_revoked") -> return Err("access_revoked")
    Err(_) -> return Ok(FailedTurn("turn_result_unavailable"))
  end
  if Monotonic.now_nanos() >= claim.deadline_ns do return Ok(FailedTurn("turn_timeout")) end
  let output = case run_chat_turn(config, turn, %{options | deadline_ns: Some(claim.deadline_ns)}) do
    Ok(output) -> output
    Err("chat_invalid_route") -> return Ok(FailedTurn("turn_config_unavailable"))
    Err(_) -> return Ok(FailedTurn("turn_result_unavailable"))
  end
  case output.outcome do
    "chat_turn_deadline" -> return Ok(FailedTurn("turn_timeout"))
    "chat_opted_out" | "chat_guard_blocked" -> return Ok(FailedTurn("turn_refused"))
    _ -> ()
  end
  if Monotonic.now_nanos() >= claim.deadline_ns do return Ok(FailedTurn("turn_timeout")) end
  case stage_turn_actions(pool, token, turn, output.artifacts) do
    Ok(offers) -> Ok(CheckedTurn(turn, output, offers))
    Err(_) -> Ok(FailedTurn("turn_action_unavailable"))
  end
end

## Pass a route-scoped thread and a stored ask ID after committing the ask receipt.
## The factory binds server-owned settings to the claimed result authority.
## Use the same server-owned API database URL used to open the pool.
## Replay the receipt range through the authenticated frame reader.
pub fn execute_chat_turn(pool :: PoolHandle, database_url :: String, session_token :: String, thread :: ResultThread,
  request_id :: String, configure :: Fun(ResultTurn) -> ChatTurnConfig!String,
  options :: ChatTurnOptions) -> ChatTurnExecution!String do
  if !exact_uuid(request_id) do return Ok(TurnClosed) end
  let budget = start_chat_turn_budget(options.try_harder)
  let reads :: ChatReadBudget = budget.reads
  let standard_deadline = reads.deadline_ns
  let deadline = Math.min(standard_deadline, Option.unwrap_or(options.deadline_ns, standard_deadline))
  case claim_turn(pool, session_token, thread, request_id, deadline)? do
    InFlight -> Ok(TurnInFlight)
    Closed -> Ok(TurnClosed)
    Claimed(claim) ->
      let input = run_claim(pool, session_token, thread, claim, configure, options)?
      publish(pool, database_url, session_token, thread, claim, input)
  end
end
